/*
 * cl_stack_webview_helper.cc: a webview window in its own process, driven
 * over standard input and output. It uses only the shim ABI of
 * cl_stack_webview.h, from the library that sits beside it.
 *
 * Contract: cl-stack docs/capabilities/cl-stack-webview.md, "The helper
 * executable". The token never comes in the arguments and is never printed.
 * Nothing here binds a function into the page or evaluates script in it.
 *
 * Exit codes: 0 normal end, 2 usage error, 3 the web engine is missing,
 * 4 the window could not be created.
 */
#include "cl_stack_webview.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#if defined(_WIN32)
#include <windows.h>

#include <fcntl.h>
#include <io.h>
#include <shellapi.h>
#else
#include <unistd.h>
#endif

#ifndef CLSW_PLATFORM
#if defined(_WIN32) && (defined(_M_X64) || defined(__x86_64__))
#define CLSW_PLATFORM "windows-amd64"
#elif defined(_WIN32) && (defined(_M_ARM64) || defined(__aarch64__))
#define CLSW_PLATFORM "windows-arm64"
#elif defined(__APPLE__) && defined(__aarch64__)
#define CLSW_PLATFORM "darwin-arm64"
#elif defined(__APPLE__)
#define CLSW_PLATFORM "darwin-amd64"
#elif defined(__aarch64__)
#define CLSW_PLATFORM "linux-arm64"
#else
#define CLSW_PLATFORM "linux-amd64"
#endif
#endif

namespace {

const int exit_ok = 0;
const int exit_usage = 2;
const int exit_no_runtime = 3;
const int exit_no_window = 4;

const char usage[] =
    "usage: cl-stack-webview-helper --url URL [--title TITLE] [--width N] "
    "[--height N] [--token-field NAME] [--token-stdin] [--debug]\n"
    "       cl-stack-webview-helper --version\n"
    "URL is http on 127.0.0.1, localhost or [::1]. The token comes from "
    "CL_STACK_WEBVIEW_TOKEN or, with --token-stdin, the first line of "
    "standard input; never from the arguments.\n";

/* Messages never repeat an argument or a token. */
int fail(int code, const char *message) {
  std::fprintf(stderr, "cl-stack-webview-helper: %s\n", message);
  if (code == exit_usage) {
    std::fputs(usage, stderr);
  }
  std::fflush(stderr);
  return code;
}

/* ---- environment ---- */

bool get_environment(const char *name, std::string &value) {
#if defined(_WIN32)
  std::wstring wide_name(name, name + std::strlen(name));
  DWORD length = GetEnvironmentVariableW(wide_name.c_str(), nullptr, 0);
  if (length == 0) {
    return false;
  }
  std::wstring wide(length, L'\0');
  DWORD written = GetEnvironmentVariableW(wide_name.c_str(), &wide[0], length);
  wide.resize(written);
  int size = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), -1, nullptr, 0,
                                 nullptr, nullptr);
  if (size <= 1) {
    value.clear();
    return true;
  }
  value.assign(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), -1, &value[0], size, nullptr,
                      nullptr);
  value.resize(static_cast<size_t>(size) - 1);
  return true;
#else
  const char *found = std::getenv(name);
  if (!found) {
    return false;
  }
  value = found;
  return true;
#endif
}

void remove_environment(const char *name) {
#if defined(_WIN32)
  std::wstring wide_name(name, name + std::strlen(name));
  SetEnvironmentVariableW(wide_name.c_str(), nullptr);
  _putenv_s(name, "");
#else
  unsetenv(name);
#endif
}

/* ---- standard input: raw reads, so no stream lock is held at exit ---- */

class input_reader {
public:
  /* False at the end of input when nothing more was read. */
  bool read_line(std::string &line) {
    line.clear();
    for (;;) {
      while (m_position < m_length) {
        char c = m_buffer[m_position++];
        if (c == '\n') {
          strip(line);
          return true;
        }
        if (line.size() < max_line) {
          line.push_back(c);
        }
      }
      if (m_end || !fill()) {
        m_end = true;
        strip(line);
        return !line.empty();
      }
    }
  }

private:
  static const size_t max_line = 65536;

  static void strip(std::string &line) {
    if (!line.empty() && line.back() == '\r') {
      line.pop_back();
    }
  }

  bool fill() {
    m_position = 0;
    m_length = 0;
#if defined(_WIN32)
    HANDLE handle = GetStdHandle(STD_INPUT_HANDLE);
    DWORD read = 0;
    if (!handle || handle == INVALID_HANDLE_VALUE ||
        !ReadFile(handle, m_buffer, sizeof(m_buffer), &read, nullptr) ||
        read == 0) {
      return false;
    }
    m_length = read;
#else
    ssize_t count = ::read(0, m_buffer, sizeof(m_buffer));
    if (count <= 0) {
      return false;
    }
    m_length = static_cast<size_t>(count);
#endif
    return true;
  }

  char m_buffer[4096];
  size_t m_position = 0;
  size_t m_length = 0;
  bool m_end = false;
};

/* ---- standard output: one LF-terminated line at a time, flushed ---- */

struct shared_state {
  std::mutex output;
  std::mutex gate; /* guards gone and the calls made from the input thread */
  bool gone = false;
  bool ended = false; /* close or end of input asked for the end: UI thread */
  clsw_webview *webview = nullptr;
  input_reader input;
};

/* Never freed: the input thread may still be blocked in a read at exit. */
shared_state *state() {
  static shared_state *instance = new shared_state;
  return instance;
}

void write_line(const std::string &line) {
  std::lock_guard<std::mutex> lock(state()->output);
  std::fwrite(line.data(), 1, line.size(), stdout);
  std::fputc('\n', stdout);
  std::fflush(stdout);
}

/* ---- arguments ---- */

bool matches(const std::string &text, size_t minimum, size_t maximum,
             const char *extra) {
  if (text.size() < minimum || text.size() > maximum) {
    return false;
  }
  for (unsigned char c : text) {
    bool alnum = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                 (c >= '0' && c <= '9');
    if (!alnum && !(c != 0 && std::strchr(extra, c))) {
      return false;
    }
  }
  return true;
}

bool valid_token(const std::string &token) {
  return matches(token, 32, 512, "_-");
}

bool valid_field(const std::string &field) {
  return matches(field, 1, 64, "_.-");
}

/* A positive integer of at most six digits. */
bool parse_positive(const std::string &text, int &value) {
  if (text.empty() || text.size() > 6) {
    return false;
  }
  int number = 0;
  for (unsigned char c : text) {
    if (c < '0' || c > '9') {
      return false;
    }
    number = number * 10 + (c - '0');
  }
  if (number <= 0) {
    return false;
  }
  value = number;
  return true;
}

std::string lower(std::string text) {
  for (char &c : text) {
    if (c >= 'A' && c <= 'Z') {
      c = static_cast<char>(c - 'A' + 'a');
    }
  }
  return text;
}

/* http, no userinfo, host exactly 127.0.0.1, localhost or [::1], optional
 * port. Parsed, not prefix-matched. */
bool loopback_http_url(const std::string &url) {
  for (unsigned char c : url) {
    if (c <= 0x20 || c == 0x7f || c == '\\') {
      return false;
    }
  }
  const std::string scheme = "http://";
  if (url.size() <= scheme.size() ||
      lower(url.substr(0, scheme.size())) != scheme) {
    return false;
  }
  size_t end = url.find_first_of("/?#", scheme.size());
  std::string authority = url.substr(
      scheme.size(), end == std::string::npos ? end : end - scheme.size());
  if (authority.empty() || authority.find('@') != std::string::npos) {
    return false;
  }
  std::string host;
  std::string rest;
  if (authority[0] == '[') {
    size_t close = authority.find(']');
    if (close == std::string::npos) {
      return false;
    }
    host = authority.substr(0, close + 1);
    rest = authority.substr(close + 1);
    if (host != "[::1]") {
      return false;
    }
  } else {
    size_t colon = authority.find(':');
    host = lower(authority.substr(0, colon));
    rest = colon == std::string::npos ? "" : authority.substr(colon);
    if (host != "127.0.0.1" && host != "localhost") {
      return false;
    }
  }
  if (rest.empty()) {
    return true;
  }
  int port = 0;
  return rest[0] == ':' && parse_positive(rest.substr(1), port) &&
         port <= 65535;
}

/* NAME=TOKEN appended to the query, before any fragment. */
std::string with_token(const std::string &url, const std::string &field,
                       const std::string &token) {
  size_t hash = url.find('#');
  std::string head = url.substr(0, hash);
  std::string fragment = hash == std::string::npos ? "" : url.substr(hash);
  if (head.find('?') == std::string::npos) {
    head += '?';
  } else if (head.back() != '?' && head.back() != '&') {
    head += '&';
  }
  return head + field + "=" + token + fragment;
}

struct options {
  std::string url;
  std::string title;
  std::string token_field = "token-gate";
  int width = 640;
  int height = 480;
  bool token_stdin = false;
  bool debug = false;
};

/* 0, or the usage error's message. */
const char *parse_arguments(const std::vector<std::string> &arguments,
                            options &result) {
  bool have_url = false, have_title = false, have_width = false,
       have_height = false, have_field = false;
  for (size_t i = 0; i < arguments.size(); ++i) {
    const std::string &argument = arguments[i];
    bool takes_value = argument == "--url" || argument == "--title" ||
                       argument == "--width" || argument == "--height" ||
                       argument == "--token-field";
    if (takes_value) {
      if (i + 1 >= arguments.size()) {
        return "an option is missing its value";
      }
      const std::string &value = arguments[++i];
      if (argument == "--url") {
        if (have_url) {
          return "--url is given twice";
        }
        have_url = true;
        if (!loopback_http_url(value)) {
          return "--url must be an http URL on 127.0.0.1, localhost or [::1]";
        }
        result.url = value;
      } else if (argument == "--title") {
        if (have_title) {
          return "--title is given twice";
        }
        have_title = true;
        result.title = value;
      } else if (argument == "--width") {
        if (have_width || !parse_positive(value, result.width)) {
          return "--width must be one positive integer";
        }
        have_width = true;
      } else if (argument == "--height") {
        if (have_height || !parse_positive(value, result.height)) {
          return "--height must be one positive integer";
        }
        have_height = true;
      } else {
        if (have_field || !valid_field(value)) {
          return "--token-field must be 1 to 64 characters of [A-Za-z0-9_.-]";
        }
        have_field = true;
        result.token_field = value;
      }
    } else if (argument == "--token-stdin") {
      result.token_stdin = true;
    } else if (argument == "--debug") {
      result.debug = true;
    } else {
      return "unknown option";
    }
  }
  if (!have_url) {
    return "--url is required";
  }
  return nullptr;
}

/* ---- commands (UI thread, inside clsw_run) ---- */

bool absolute_file(const std::string &file) {
#if defined(_WIN32)
  bool drive = file.size() >= 3 &&
               ((file[0] >= 'A' && file[0] <= 'Z') ||
                (file[0] >= 'a' && file[0] <= 'z')) &&
               file[1] == ':' && (file[2] == '\\' || file[2] == '/');
  bool unc = file.size() >= 3 && file[0] == '\\' && file[1] == '\\';
  return drive || unc;
#else
  return !file.empty() && file[0] == '/';
#endif
}

bool write_file(const std::string &file, const unsigned char *data,
                size_t size) {
#if defined(_WIN32)
  int length = MultiByteToWideChar(CP_UTF8, 0, file.c_str(), -1, nullptr, 0);
  if (length <= 1) {
    return false;
  }
  std::wstring wide(static_cast<size_t>(length), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, file.c_str(), -1, &wide[0], length);
  FILE *stream = _wfopen(wide.c_str(), L"wb");
#else
  FILE *stream = std::fopen(file.c_str(), "wb");
#endif
  if (!stream) {
    return false;
  }
  bool ok = std::fwrite(data, 1, size, stream) == size;
  return std::fclose(stream) == 0 && ok;
}

const char *code_message(int code) {
  switch (code) {
  case CLSW_ERROR_INVALID_ARGUMENT:
    return "invalid argument";
  case CLSW_ERROR_INVALID_STATE:
    return "invalid state";
  case CLSW_ERROR_CANCELED:
    return "canceled";
  case CLSW_ERROR_MISSING_RUNTIME:
    return "the web engine is missing";
  case CLSW_ERROR_UNSUPPORTED:
    return "not supported on this platform";
  case CLSW_ERROR_TIMEOUT:
    return "timed out";
  case CLSW_ERROR_WRONG_THREAD:
    return "wrong thread";
  default:
    return "failed";
  }
}

void reply(const std::string &word, int code) {
  if (code == CLSW_OK) {
    write_line("ok " + word);
  } else {
    write_line("error " + word + " " + code_message(code));
  }
}

void run_command(const std::string &line) {
  shared_state *s = state();
  size_t space = line.find(' ');
  std::string word = line.substr(0, space);
  std::string rest = space == std::string::npos ? "" : line.substr(space + 1);
  if (word == "title") {
    reply(word, clsw_set_title(s->webview, rest.c_str()));
  } else if (word == "size") {
    size_t middle = rest.find(' ');
    int width = 0, height = 0;
    if (middle == std::string::npos ||
        !parse_positive(rest.substr(0, middle), width) ||
        !parse_positive(rest.substr(middle + 1), height)) {
      reply(word, CLSW_ERROR_INVALID_ARGUMENT);
    } else {
      reply(word, clsw_set_size(s->webview, width, height, CLSW_HINT_NONE));
    }
  } else if (word == "capture") {
    if (!absolute_file(rest)) {
      write_line("error capture the file must be absolute");
      return;
    }
    unsigned char *data = nullptr;
    size_t size = 0;
    int code = clsw_capture_png(s->webview, 10000, &data, &size);
    if (code != CLSW_OK) {
      reply(word, code);
    } else if (!write_file(rest, data, size)) {
      write_line("error capture the file could not be written");
    } else {
      write_line("ok capture " + std::to_string(size));
    }
    clsw_free(data);
  } else if (word == "close" && space == std::string::npos) {
    write_line("ok close");
    s->ended = true;
    clsw_terminate(s->webview);
  } else {
    write_line("error " + word + " unknown command");
  }
}

void on_command(void *argument) {
  std::string *line = static_cast<std::string *>(argument);
  run_command(*line);
  delete line;
}

void on_end_of_input(void *) {
  shared_state *s = state();
  s->ended = true;
  clsw_terminate(s->webview);
}

/* Every line is one queued call; the shim keeps their order and holds them
 * back during a capture, so each command is answered before the next runs
 * and the end of input is the last of them. */
void read_commands() {
  shared_state *s = state();
  std::string line;
  for (;;) {
    bool more = s->input.read_line(line);
    std::lock_guard<std::mutex> lock(s->gate);
    if (s->gone) {
      return;
    }
    if (!more) {
      clsw_dispatch(s->webview, on_end_of_input, nullptr);
      return;
    }
    std::string *copy = new std::string(line);
    if (clsw_dispatch(s->webview, on_command, copy) != CLSW_OK) {
      delete copy;
    }
  }
}

int run(const std::vector<std::string> &arguments) {
  if (arguments.size() == 1 && arguments[0] == "--version") {
    write_line(clsw_library_version());
    return exit_ok;
  }

  options opts;
  if (const char *message = parse_arguments(arguments, opts)) {
    return fail(exit_usage, message);
  }

  /* The token: the first line of standard input, or the variable. */
  shared_state *s = state();
  std::string token;
  if (opts.token_stdin) {
    if (!s->input.read_line(token) || token.empty()) {
      remove_environment("CL_STACK_WEBVIEW_TOKEN");
      return fail(exit_usage, "--token-stdin: no token on standard input");
    }
  } else {
    get_environment("CL_STACK_WEBVIEW_TOKEN", token);
  }
  /* Child processes of the web engine inherit the environment. */
  remove_environment("CL_STACK_WEBVIEW_TOKEN");
  if (!token.empty() && !valid_token(token)) {
    return fail(exit_usage,
                "the token must be 32 to 512 characters of [A-Za-z0-9_-]");
  }
  std::string url =
      token.empty() ? opts.url : with_token(opts.url, opts.token_field, token);

  /* The web engine, before any window. */
  std::string directory;
  bool have_directory =
      get_environment("CL_STACK_WEBVIEW_RUNTIME", directory) &&
      !directory.empty();
  const char *runtime_directory = have_directory ? directory.c_str() : nullptr;
  char runtime_version[128];
  int code = clsw_runtime_version(runtime_directory, runtime_version,
                                  sizeof(runtime_version));
  if (code == CLSW_OK) {
    code = clsw_create(opts.debug ? 1 : 0, runtime_directory, &s->webview);
  }
  if (code == CLSW_ERROR_MISSING_RUNTIME) {
    std::string message = std::string(clsw_runtime_name()) +
                          " is missing on " CLSW_PLATFORM;
    if (have_directory) {
      message += " (looked in " + directory + ")";
    }
    return fail(exit_no_runtime, message.c_str());
  }
  if (code == CLSW_OK) {
    code = clsw_set_title(s->webview, opts.title.c_str());
  }
  if (code == CLSW_OK) {
    code = clsw_set_size(s->webview, opts.width, opts.height, CLSW_HINT_NONE);
  }
  if (code == CLSW_OK) {
    code = clsw_navigate(s->webview, url.c_str());
  }
  if (code != CLSW_OK) {
    if (s->webview) {
      clsw_destroy(s->webview);
      s->webview = nullptr;
    }
    std::string message =
        std::string("the window could not be created: ") + code_message(code);
    return fail(exit_no_window, message.c_str());
  }

  write_line(std::string("ready ") + clsw_library_version() + " " +
             runtime_version);

  std::thread(read_commands).detach();
  clsw_run(s->webview);
  if (!s->ended) {
    write_line("closed"); /* the user closed the window */
  }
  {
    std::lock_guard<std::mutex> lock(s->gate);
    s->gone = true;
  }
  clsw_destroy(s->webview);
  return exit_ok;
}

} // namespace

int main(int argc, char **argv) {
  std::vector<std::string> arguments;
#if defined(_WIN32)
  (void)argc;
  (void)argv;
  _setmode(_fileno(stdout), _O_BINARY);
  _setmode(_fileno(stderr), _O_BINARY);
  int count = 0;
  LPWSTR *wide = CommandLineToArgvW(GetCommandLineW(), &count);
  for (int i = 1; wide && i < count; ++i) {
    int size = WideCharToMultiByte(CP_UTF8, 0, wide[i], -1, nullptr, 0, nullptr,
                                   nullptr);
    std::string argument(size > 0 ? static_cast<size_t>(size) : 1, '\0');
    if (size > 0) {
      WideCharToMultiByte(CP_UTF8, 0, wide[i], -1, &argument[0], size, nullptr,
                          nullptr);
    }
    argument.resize(std::strlen(argument.c_str()));
    arguments.push_back(argument);
  }
  if (wide) {
    LocalFree(wide);
  }
#else
  for (int i = 1; i < argc; ++i) {
    arguments.push_back(argv[i]);
  }
#endif
  int code = run(arguments);
  std::fflush(stdout);
  std::fflush(stderr);
  return code;
}
