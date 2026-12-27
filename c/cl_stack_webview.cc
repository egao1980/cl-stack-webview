/*
 * cl_stack_webview.cc: the implementation of cl_stack_webview.h over
 * webview/webview 0.12.0 (compiled into this translation unit).
 *
 * The shim owns the queue of dispatched functions and the whole loop state;
 * the toolkit is used only to wake the UI thread.
 *
 * Invariant: a dispatched function is called at most once, on the UI thread,
 * inside clsw_run and outside clsw_capture_png, in queue order; and while the
 * queue is not empty and the webview is in its loop, not capturing, not
 * draining and not terminated, a wake-up is outstanding in the toolkit.
 *
 * The toolkit's quit is sent from one place only: the end of drain(), that
 * is by the UI thread from inside that webview's own loop. clsw_terminate
 * from another thread, before the loop or after it sends nothing, so a quit
 * can never be left over for the next webview of the thread.
 */
#include "cl_stack_webview.h"

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "webview/webview.h"

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#endif

#if defined(_WIN32) || defined(WEBVIEW_GTK)
#define CLSW_HAS_CAPTURE 1
#endif

#define CLSW_STRINGIFY_1(x) #x
#define CLSW_STRINGIFY(x) CLSW_STRINGIFY_1(x)

namespace {

const char library_version[] =
    CLSW_STRINGIFY(WEBVIEW_VERSION_MAJOR) "." CLSW_STRINGIFY(
        WEBVIEW_VERSION_MINOR) "." CLSW_STRINGIFY(WEBVIEW_VERSION_PATCH);

struct queued_call {
  clsw_dispatch_fn fn;
  void *arg;
};

/* What a wake-up holds on to. It outlives the webview: clsw_destroy clears
 * the pointer, so a wake-up the toolkit delivers late finds nothing. */
struct anchor {
  clsw_webview *w;
};

} // namespace

struct clsw_webview {
  webview::webview *wv = nullptr;
  std::shared_ptr<anchor> self;
  std::mutex mutex; /* guards queue and wake_posted */
  std::deque<queued_call> queue;
  bool wake_posted = false;
  std::atomic<bool> terminated{false};
  /* UI thread only: */
  bool in_run = false;
  bool finished = false; /* clsw_run has returned */
  bool draining = false;
  bool quit_sent = false;
  int hold = 0; /* clsw_capture_png calls on the stack */
#if defined(WEBVIEW_GTK)
  /* UI thread only. A page was asked for and none has come yet: */
  bool awaiting_page = false;
  /* The size last asked for, until a capture has seen it take effect: */
  bool awaiting_size = false;
  int width = 0;
  int height = 0;
#endif
};

namespace {

int to_code(webview_error_t error) {
  if (error == WEBVIEW_ERROR_OK) {
    return CLSW_OK;
  }
  return error < 0 ? static_cast<int>(error) : CLSW_ERROR_UNSPECIFIED;
}

int to_code(const webview::noresult &result) {
  return result.ok() ? CLSW_OK : to_code(result.error().code());
}

/* No exception crosses the C boundary. */
template <typename Fn> int guard(Fn &&fn) noexcept {
  try {
    return fn();
  } catch (const webview::exception &e) {
    int code = to_code(e.error().code());
    return code == CLSW_OK ? CLSW_ERROR_UNSPECIFIED : code;
  } catch (...) {
    return CLSW_ERROR_UNSPECIFIED;
  }
}

void drain(clsw_webview *w);

void on_wake(const std::shared_ptr<anchor> &a) {
  clsw_webview *w = a->w;
  if (!w) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(w->mutex);
    w->wake_posted = false;
  }
  if (!w->in_run || w->hold > 0 || w->draining) {
    /* Not consumed for good: clsw_run posts a wake-up on entry, the end of a
     * capture posts one, an active drain loops until the queue is empty. */
    return;
  }
  drain(w);
}

/* Post one wake-up unless one is outstanding. The mutex is held. */
int wake_locked(clsw_webview *w) {
  if (w->wake_posted) {
    return CLSW_OK;
  }
  std::shared_ptr<anchor> a = w->self;
  int code = guard([&] { return to_code(w->wv->dispatch([a] { on_wake(a); })); });
  if (code == CLSW_OK) {
    w->wake_posted = true;
  }
  return code;
}

void drain(clsw_webview *w) {
  w->draining = true;
  for (;;) {
    if (w->terminated.load()) {
      break; /* the rest stays queued until clsw_destroy drops it */
    }
    queued_call call;
    {
      std::lock_guard<std::mutex> lock(w->mutex);
      if (w->queue.empty()) {
        break;
      }
      call = w->queue.front();
      w->queue.pop_front();
    }
    call.fn(call.arg);
  }
  w->draining = false;
  if (w->terminated.load() && !w->quit_sent) {
    w->quit_sent = true;
    guard([&] { return to_code(w->wv->terminate()); });
  }
}

#if defined(CLSW_HAS_CAPTURE)
bool cancelled(const clsw_webview *w) {
  return w->terminated.load() && !w->finished;
}
#endif

#if defined(_WIN32)

std::wstring widen(const char *text) {
  if (!text || !*text) {
    return {};
  }
  int length = MultiByteToWideChar(CP_UTF8, 0, text, -1, nullptr, 0);
  if (length <= 1) {
    return {};
  }
  std::wstring wide(static_cast<size_t>(length), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text, -1, &wide[0], length);
  wide.resize(static_cast<size_t>(length) - 1);
  return wide;
}

std::string narrow(const wchar_t *text) {
  if (!text || !*text) {
    return {};
  }
  int length =
      WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
  if (length <= 1) {
    return {};
  }
  std::string utf8(static_cast<size_t>(length), '\0');
  WideCharToMultiByte(CP_UTF8, 0, text, -1, &utf8[0], length, nullptr, nullptr);
  utf8.resize(static_cast<size_t>(length) - 1);
  return utf8;
}

/* The directory as the loader wants it: no trailing separator. */
std::wstring loader_directory(const char *directory) {
  std::wstring wide = widen(directory);
  while (wide.size() > 3 && (wide.back() == L'\\' || wide.back() == L'/')) {
    wide.pop_back();
  }
  return wide;
}

/* The engine version for DIRECTORY (NULL: the installed runtime). The loader
 * is asked about exactly that directory, so an empty one is "missing". */
int engine_version(const char *directory, std::string &version) {
  std::wstring wide = loader_directory(directory);
  if (directory && wide.empty()) {
    return CLSW_ERROR_MISSING_RUNTIME;
  }
  LPWSTR found = nullptr;
  HRESULT hr = GetAvailableCoreWebView2BrowserVersionString(
      directory ? wide.c_str() : nullptr, &found);
  if (FAILED(hr) || !found || !*found) {
    if (found) {
      CoTaskMemFree(found);
    }
    return CLSW_ERROR_MISSING_RUNTIME;
  }
  version = narrow(found);
  CoTaskMemFree(found);
  return version.empty() ? CLSW_ERROR_MISSING_RUNTIME : CLSW_OK;
}

/* A quit posted for a loop that is gone must not end the next one. */
void drop_stale_quit() {
  MSG msg;
  while (PeekMessageW(&msg, nullptr, WM_QUIT, WM_QUIT, PM_REMOVE)) {
  }
}

/* webview 0.12.0 creates its WebView2 environment with no browser folder, so
 * the loader's own override variable carries the directory, for the time of
 * the creation only. The directory was checked before: no silent fallback. */
std::mutex &creation_mutex() {
  static std::mutex mutex;
  return mutex;
}

class browser_folder_scope {
public:
  explicit browser_folder_scope(const std::wstring &directory)
      : m_active(!directory.empty()) {
    if (!m_active) {
      return;
    }
    DWORD length = GetEnvironmentVariableW(name(), nullptr, 0);
    if (length > 0) {
      m_old.resize(length);
      DWORD written = GetEnvironmentVariableW(name(), &m_old[0], length);
      m_old.resize(written);
      m_had_old = true;
    }
    SetEnvironmentVariableW(name(), directory.c_str());
  }
  ~browser_folder_scope() {
    if (m_active) {
      SetEnvironmentVariableW(name(), m_had_old ? m_old.c_str() : nullptr);
    }
  }
  browser_folder_scope(const browser_folder_scope &) = delete;
  browser_folder_scope &operator=(const browser_folder_scope &) = delete;

private:
  static const wchar_t *name() { return L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER"; }
  bool m_active;
  bool m_had_old = false;
  std::wstring m_old;
};

struct capture_state {
  bool done = false;
  HRESULT hr = E_FAIL;
};

/* The state is shared, so a completion that arrives after a timeout touches
 * only the heap. */
class capture_handler final
    : public ICoreWebView2CapturePreviewCompletedHandler {
public:
  explicit capture_handler(std::shared_ptr<capture_state> state)
      : m_state(std::move(state)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
    if (!object) {
      return E_POINTER;
    }
    if (IsEqualIID(riid, __uuidof(IUnknown)) ||
        IsEqualIID(riid,
                   __uuidof(ICoreWebView2CapturePreviewCompletedHandler))) {
      *object = static_cast<ICoreWebView2CapturePreviewCompletedHandler *>(this);
      AddRef();
      return S_OK;
    }
    *object = nullptr;
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++m_references; }
  ULONG STDMETHODCALLTYPE Release() override {
    ULONG left = --m_references;
    if (left == 0) {
      delete this;
    }
    return left;
  }
  HRESULT STDMETHODCALLTYPE Invoke(HRESULT hr) override {
    m_state->hr = hr;
    m_state->done = true;
    return S_OK;
  }

private:
  ~capture_handler() = default;
  std::shared_ptr<capture_state> m_state;
  std::atomic<ULONG> m_references{1};
};

/* Run the message loop until STATE is done, the deadline, or termination.
 * Wake-ups dispatched here return at once: w->hold is set. */
int pump_until_done(clsw_webview *w, const capture_state &state,
                    ULONGLONG deadline) {
  for (;;) {
    MSG msg;
    while (!state.done && PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
      if (msg.message == WM_QUIT) {
        /* Swallowed here; drain() sends it again from inside the loop. */
        w->terminated.store(true);
        continue;
      }
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
    if (state.done) {
      return CLSW_OK;
    }
    if (cancelled(w)) {
      return CLSW_ERROR_CANCELED;
    }
    ULONGLONG now = GetTickCount64();
    if (now >= deadline) {
      return CLSW_ERROR_TIMEOUT;
    }
    ULONGLONG left = deadline - now;
    MsgWaitForMultipleObjectsEx(0, nullptr,
                                static_cast<DWORD>(left < 50 ? left : 50),
                                QS_ALLINPUT, MWMO_INPUTAVAILABLE);
  }
}

/* One CapturePreview into BYTES. CLSW_ERROR_UNSPECIFIED: the engine refused
 * or failed this attempt (it does while a navigation is committing). */
int capture_once(clsw_webview *w, ICoreWebView2 *core, ULONGLONG deadline,
                 std::vector<unsigned char> &bytes) {
  IStream *stream = nullptr;
  if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)) || !stream) {
    return CLSW_ERROR_UNSPECIFIED;
  }
  auto state = std::make_shared<capture_state>();
  auto *handler = new capture_handler(state);
  HRESULT hr = core->CapturePreview(
      COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG, stream, handler);
  handler->Release();
  int code = FAILED(hr) ? CLSW_ERROR_UNSPECIFIED
                        : pump_until_done(w, *state, deadline);
  if (code == CLSW_OK && FAILED(state->hr)) {
    code = CLSW_ERROR_UNSPECIFIED;
  }
  if (code == CLSW_OK) {
    STATSTG stat{};
    LARGE_INTEGER start{};
    if (FAILED(stream->Stat(&stat, STATFLAG_NONAME)) ||
        stat.cbSize.QuadPart == 0 || stat.cbSize.QuadPart > 0x7fffffff ||
        FAILED(stream->Seek(start, STREAM_SEEK_SET, nullptr))) {
      code = CLSW_ERROR_UNSPECIFIED;
    } else {
      bytes.resize(static_cast<size_t>(stat.cbSize.QuadPart));
      ULONG read = 0;
      if (FAILED(stream->Read(bytes.data(), static_cast<ULONG>(bytes.size()),
                              &read)) ||
          read != bytes.size()) {
        code = CLSW_ERROR_UNSPECIFIED;
      }
    }
  }
  stream->Release();
  return code;
}

/* Let the loop run for MILLISECONDS between two attempts. */
int pump_for(clsw_webview *w, ULONGLONG milliseconds, ULONGLONG deadline) {
  capture_state never;
  ULONGLONG until = GetTickCount64() + milliseconds;
  int code = pump_until_done(w, never, until < deadline ? until : deadline);
  return code == CLSW_ERROR_TIMEOUT ? CLSW_OK : code;
}

int capture_png(clsw_webview *w, int timeout_ms,
                std::vector<unsigned char> &bytes) {
  auto controller_result = w->wv->browser_controller();
  if (!controller_result.ok() || !controller_result.value()) {
    return CLSW_ERROR_INVALID_STATE;
  }
  auto *controller =
      static_cast<ICoreWebView2Controller *>(controller_result.value());
  ICoreWebView2 *core = nullptr;
  if (FAILED(controller->get_CoreWebView2(&core)) || !core) {
    return CLSW_ERROR_INVALID_STATE;
  }
  ULONGLONG deadline = GetTickCount64() + static_cast<ULONGLONG>(timeout_ms);
  int code;
  for (;;) {
    code = capture_once(w, core, deadline, bytes);
    if (code != CLSW_ERROR_UNSPECIFIED) {
      break;
    }
    if (GetTickCount64() >= deadline) {
      break; /* the last attempt's failure is the result */
    }
    int waited = pump_for(w, 50, deadline);
    if (waited != CLSW_OK) {
      code = waited;
      break;
    }
  }
  core->Release();
  return code;
}

#elif defined(WEBVIEW_GTK)

/* WebKitGTK is used from one thread for the life of the process: the thread
 * that initialized it, which the first web view does. WebKit says so in
 * WTF/wtf/generic/MainThreadGeneric.cpp and aborts the process elsewhere
 * (RELEASE_ASSERT(RunLoop::isMain())); GTK 3 asks for the thread of gtk_init.
 * The mark is thread local, not a stored thread id: the system may give the
 * id of an ended thread to a new one, and WebKit still aborts there. */
thread_local bool toolkit_thread = false;

/* Claim the toolkit for this thread, or say that another one has it. Nothing
 * is claimed when there is no display: WebKit was not touched then. */
int claim_toolkit() {
  static std::mutex mutex;
  static bool claimed = false;
  std::lock_guard<std::mutex> lock(mutex);
  if (claimed) {
    return toolkit_thread ? CLSW_OK : CLSW_ERROR_WRONG_THREAD;
  }
  if (!gtk_init_check(nullptr, nullptr)) {
    return CLSW_ERROR_UNSPECIFIED;
  }
  toolkit_thread = true;
  claimed = true;
  return CLSW_OK;
}

/* The window, or NULL once the user has closed it. */
GtkWindow *live_window(clsw_webview *w) {
  auto window = w->wv->window();
  return window.ok() && window.value() ? GTK_WINDOW(window.value()) : nullptr;
}

/* Never NULL: the engine holds a reference until it is deleted. */
WebKitWebView *web_view(clsw_webview *w) {
  return WEBKIT_WEB_VIEW(w->wv->browser_controller().value());
}

void on_load_changed(WebKitWebView *, WebKitLoadEvent event, gpointer data) {
  /* FINISHED without COMMITTED: a load that ended with no page. */
  if (event == WEBKIT_LOAD_COMMITTED || event == WEBKIT_LOAD_FINISHED) {
    static_cast<clsw_webview *>(data)->awaiting_page = false;
  }
}

/* Makes a blocking iteration of the default context return at least every
 * 50 ms, so that deadlines are looked at. */
class ticker {
public:
  ticker() : m_source(g_timeout_source_new(50)) {
    g_source_set_callback(
        m_source, [](gpointer) -> gboolean { return G_SOURCE_CONTINUE; },
        nullptr, nullptr);
    g_source_attach(m_source, nullptr);
  }
  ~ticker() {
    g_source_destroy(m_source);
    g_source_unref(m_source);
  }
  ticker(const ticker &) = delete;
  ticker &operator=(const ticker &) = delete;

private:
  GSource *m_source;
};

/* Run the main loop until DONE says so, the deadline (monotonic
 * microseconds), termination, or the end of the window. Wake-ups dispatched
 * here return at once: w->hold is set. */
template <typename Done>
int pump_until(clsw_webview *w, gint64 deadline, Done done) {
  ticker tick;
  for (;;) {
    if (!live_window(w)) {
      /* The user closed it. The engine's own quit may be used up in here,
       * so clsw_run must not start its loop afterwards. */
      w->terminated.store(true);
      return w->finished ? CLSW_ERROR_INVALID_STATE : CLSW_ERROR_CANCELED;
    }
    if (cancelled(w)) {
      return CLSW_ERROR_CANCELED;
    }
    if (done()) {
      return CLSW_OK;
    }
    if (g_get_monotonic_time() >= deadline) {
      return CLSW_ERROR_TIMEOUT;
    }
    g_main_context_iteration(nullptr, TRUE);
  }
}

/* Let the loop run for MILLISECONDS between two attempts. */
int pump_for(clsw_webview *w, int milliseconds, gint64 deadline) {
  gint64 until =
      g_get_monotonic_time() + milliseconds * G_GINT64_CONSTANT(1000);
  int code = pump_until(w, until < deadline ? until : deadline,
                        [] { return false; });
  return code == CLSW_ERROR_TIMEOUT ? CLSW_OK : code;
}

struct surface_deleter {
  void operator()(cairo_surface_t *surface) const {
    cairo_surface_destroy(surface);
  }
};
using surface_ptr = std::unique_ptr<cairo_surface_t, surface_deleter>;

struct capture_state {
  bool done = false;
  surface_ptr surface;
};

/* The state is shared, so an answer that arrives after a timeout touches
 * only the heap. */
void on_snapshot(GObject *source, GAsyncResult *result, gpointer data) {
  std::unique_ptr<std::shared_ptr<capture_state>> state(
      static_cast<std::shared_ptr<capture_state> *>(data));
  GError *error = nullptr;
  (*state)->surface.reset(webkit_web_view_get_snapshot_finish(
      WEBKIT_WEB_VIEW(source), result, &error));
  g_clear_error(&error);
  (*state)->done = true;
}

/* One snapshot into SURFACE. CLSW_ERROR_UNSPECIFIED: the engine failed this
 * attempt. The web process answers, so a page that keeps it busy answers
 * late or never: the deadline ends the wait. */
int capture_once(clsw_webview *w, gint64 deadline, surface_ptr &surface) {
  auto state = std::make_shared<capture_state>();
  GCancellable *cancellable = g_cancellable_new();
  webkit_web_view_get_snapshot(
      web_view(w), WEBKIT_SNAPSHOT_REGION_VISIBLE, WEBKIT_SNAPSHOT_OPTIONS_NONE,
      cancellable, on_snapshot, new std::shared_ptr<capture_state>(state));
  int code = pump_until(w, deadline, [&] { return state->done; });
  if (code != CLSW_OK) {
    g_cancellable_cancel(cancellable);
  }
  g_object_unref(cancellable);
  if (code == CLSW_OK) {
    if (!state->surface ||
        cairo_surface_status(state->surface.get()) != CAIRO_STATUS_SUCCESS) {
      return CLSW_ERROR_UNSPECIFIED;
    }
    surface = std::move(state->surface);
  }
  return code;
}

/* A resize goes to the display server and back, then to the web process.
 * True when the view, which fills the window, has the size asked for and
 * SURFACE shows all of it. The size of the window says too little: it is new
 * before the view is laid out again, and an old picture fits the old view. */
bool settled(clsw_webview *w, cairo_surface_t *surface) {
  GtkWidget *view = GTK_WIDGET(web_view(w));
  if (w->awaiting_size && (gtk_widget_get_allocated_width(view) != w->width ||
                           gtk_widget_get_allocated_height(view) != w->height)) {
    return false;
  }
  int scale = gtk_widget_get_scale_factor(view);
  return cairo_surface_get_type(surface) != CAIRO_SURFACE_TYPE_IMAGE ||
         (cairo_image_surface_get_width(surface) ==
              gtk_widget_get_allocated_width(view) * scale &&
          cairo_image_surface_get_height(surface) ==
              gtk_widget_get_allocated_height(view) * scale);
}

cairo_status_t append_png(void *closure, const unsigned char *data,
                          unsigned int length) {
  try {
    auto *bytes = static_cast<std::vector<unsigned char> *>(closure);
    bytes->insert(bytes->end(), data, data + length);
    return CAIRO_STATUS_SUCCESS;
  } catch (...) {
    return CAIRO_STATUS_WRITE_ERROR;
  }
}

int capture_png(clsw_webview *w, int timeout_ms,
                std::vector<unsigned char> &bytes) {
  gint64 deadline =
      g_get_monotonic_time() + timeout_ms * G_GINT64_CONSTANT(1000);
  /* Before the first page there is nothing to show. */
  int code = pump_until(w, deadline, [w] { return !w->awaiting_page; });
  if (code != CLSW_OK) {
    return code;
  }
  /* A window manager may refuse the size, and scroll bars may take some of
   * the view: after half a second the picture is taken as it is. */
  gint64 patience = g_get_monotonic_time() + 500 * G_GINT64_CONSTANT(1000);
  surface_ptr surface;
  for (;;) {
    code = capture_once(w, deadline, surface);
    gint64 now = g_get_monotonic_time();
    if (code == CLSW_OK) {
      if (settled(w, surface.get()) || now >= patience || now >= deadline) {
        w->awaiting_size = false;
        break;
      }
    } else if (code != CLSW_ERROR_UNSPECIFIED || now >= deadline) {
      return code; /* the last attempt's failure is the result */
    }
    code = pump_for(w, 50, deadline);
    if (code != CLSW_OK) {
      return code;
    }
  }
  return cairo_surface_write_to_png_stream(surface.get(), append_png, &bytes) ==
                 CAIRO_STATUS_SUCCESS
             ? CLSW_OK
             : CLSW_ERROR_UNSPECIFIED;
}

#endif /* WEBVIEW_GTK */

} // namespace

extern "C" {

int clsw_abi_version(void) { return CLSW_ABI_VERSION; }

const char *clsw_library_version(void) { return library_version; }

const char *clsw_runtime_name(void) {
#if defined(_WIN32)
  return "Microsoft Edge WebView2 Runtime";
#elif defined(__APPLE__)
  return "WKWebView";
#else
  return "WebKitGTK";
#endif
}

int clsw_features(void) {
#if defined(CLSW_HAS_CAPTURE)
  return CLSW_FEATURE_CAPTURE;
#else
  return 0;
#endif
}

int clsw_runtime_version(const char *runtime_directory, char *buffer,
                         size_t size) {
  if (!buffer || size == 0) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  return guard([&]() -> int {
    std::string version;
#if defined(_WIN32)
    int code = engine_version(runtime_directory, version);
    if (code != CLSW_OK) {
      return code;
    }
#elif defined(__APPLE__)
    /* WKWebView is part of the OS: no directory holds another one. */
    if (runtime_directory) {
      return CLSW_ERROR_MISSING_RUNTIME;
    }
    CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.WebKit"));
    CFTypeRef value = bundle ? CFBundleGetValueForInfoDictionaryKey(
                                   bundle, kCFBundleVersionKey)
                             : nullptr;
    char text[128];
    if (!value || CFGetTypeID(value) != CFStringGetTypeID() ||
        !CFStringGetCString(static_cast<CFStringRef>(value), text, sizeof(text),
                            kCFStringEncodingUTF8)) {
      return CLSW_ERROR_MISSING_RUNTIME;
    }
    version = text;
#else
    /* WebKitGTK is a link-time dependency: no directory holds another one. */
    if (runtime_directory) {
      return CLSW_ERROR_MISSING_RUNTIME;
    }
    char text[64];
    std::snprintf(text, sizeof(text), "%u.%u.%u", webkit_get_major_version(),
                  webkit_get_minor_version(), webkit_get_micro_version());
    version = text;
#endif
    if (version.size() + 1 > size) {
      return CLSW_ERROR_INVALID_ARGUMENT;
    }
    std::memcpy(buffer, version.c_str(), version.size() + 1);
    return CLSW_OK;
  });
}

int clsw_create(int debug, const char *runtime_directory, clsw_webview **out) {
  if (!out) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  *out = nullptr;
  return guard([&]() -> int {
#if defined(_WIN32)
    std::string version;
    int code = engine_version(runtime_directory, version);
    if (code != CLSW_OK) {
      return code; /* no window was opened */
    }
    drop_stale_quit();
    std::lock_guard<std::mutex> creating(creation_mutex());
    browser_folder_scope folder(runtime_directory
                                    ? loader_directory(runtime_directory)
                                    : std::wstring());
#else
    if (runtime_directory) {
      return CLSW_ERROR_MISSING_RUNTIME;
    }
#endif
#if defined(WEBVIEW_GTK)
    int claimed = claim_toolkit();
    if (claimed != CLSW_OK) {
      return claimed; /* no window was opened, WebKit was not called */
    }
#endif
    std::unique_ptr<clsw_webview> w(new clsw_webview);
    w->self = std::make_shared<anchor>();
    w->self->w = w.get();
    w->wv = new webview::webview(debug != 0, nullptr);
#if defined(WEBVIEW_GTK)
    g_signal_connect(web_view(w.get()), "load-changed",
                     G_CALLBACK(on_load_changed), w.get());
#endif
    *out = w.release();
    return CLSW_OK;
  });
}

int clsw_destroy(clsw_webview *w) {
  if (!w) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  if (w->in_run || w->hold > 0) {
    return CLSW_ERROR_INVALID_STATE;
  }
  w->self->w = nullptr;
  {
    std::lock_guard<std::mutex> lock(w->mutex);
    w->queue.clear();
  }
#if defined(WEBVIEW_GTK)
  g_signal_handlers_disconnect_by_data(web_view(w), w);
#endif
  /* webview's destructor runs the loop once more; nothing of ours can run. */
  int code = guard([&]() -> int {
    delete w->wv;
    return CLSW_OK;
  });
  w->wv = nullptr;
#if defined(_WIN32)
  drop_stale_quit();
#endif
  delete w;
  return code;
}

int clsw_run(clsw_webview *w) {
  if (!w) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  if (w->in_run || w->hold > 0) {
    return CLSW_ERROR_INVALID_STATE;
  }
  if (w->terminated.load()) {
    /* Terminated before the loop, or the loop has run: it runs once. */
    w->finished = true;
    return CLSW_OK;
  }
  w->in_run = true;
  int code;
  {
    std::lock_guard<std::mutex> lock(w->mutex);
    code = w->queue.empty() ? CLSW_OK : wake_locked(w);
  }
  if (code == CLSW_OK) {
    code = guard([&] { return to_code(w->wv->run()); });
  }
  w->in_run = false;
  w->finished = true;
  w->terminated.store(true); /* also when the user closed the window */
#if defined(_WIN32)
  drop_stale_quit();
#endif
  return code;
}

int clsw_terminate(clsw_webview *w) {
  if (!w) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  w->terminated.store(true);
  /* The UI thread sends the toolkit's quit, from inside its loop: drain(). */
  std::lock_guard<std::mutex> lock(w->mutex);
  return wake_locked(w);
}

int clsw_dispatch(clsw_webview *w, clsw_dispatch_fn fn, void *arg) {
  if (!w || !fn) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  return guard([&]() -> int {
    std::lock_guard<std::mutex> lock(w->mutex);
    w->queue.push_back(queued_call{fn, arg});
    int code = wake_locked(w);
    if (code != CLSW_OK) {
      w->queue.pop_back();
    }
    return code;
  });
}

int clsw_set_title(clsw_webview *w, const char *title) {
  if (!w || !title) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
#if defined(WEBVIEW_GTK)
  if (!live_window(w)) {
    return CLSW_ERROR_INVALID_STATE; /* the engine would report success */
  }
#endif
  return guard([&] { return to_code(w->wv->set_title(title)); });
}

int clsw_set_size(clsw_webview *w, int width, int height, int hint) {
  if (!w || width <= 0 || height <= 0 || hint < CLSW_HINT_NONE ||
      hint > CLSW_HINT_FIXED) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
#if defined(WEBVIEW_GTK)
  if (!live_window(w)) {
    return CLSW_ERROR_INVALID_STATE;
  }
#endif
  return guard([&] {
    int code = to_code(
        w->wv->set_size(width, height, static_cast<webview_hint_t>(hint)));
#if defined(WEBVIEW_GTK)
    /* webview 0.12.0 sets the size on GTK and then returns "Invalid hint"
     * for every hint (fixed after 0.12.0). The hint was checked above, so
     * here this one code says nothing. Any other error stays an error. */
    if (code == CLSW_ERROR_INVALID_ARGUMENT) {
      code = CLSW_OK;
    }
    if (code == CLSW_OK) {
      w->awaiting_size = hint == CLSW_HINT_NONE;
      w->width = width;
      w->height = height;
    }
#endif
    return code;
  });
}

int clsw_navigate(clsw_webview *w, const char *url) {
  if (!w || !url) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  return guard([&] {
#if defined(WEBVIEW_GTK)
    if (!webkit_web_view_get_uri(web_view(w))) {
      w->awaiting_page = true; /* the first page of this webview */
    }
#endif
    return to_code(w->wv->navigate(url));
  });
}

int clsw_capture_png(clsw_webview *w, int timeout_ms, unsigned char **data,
                     size_t *size) {
  if (!w || !data || !size || timeout_ms < 0) {
    return CLSW_ERROR_INVALID_ARGUMENT;
  }
  *data = nullptr;
  *size = 0;
#if defined(CLSW_HAS_CAPTURE)
  if (cancelled(w)) {
    return CLSW_ERROR_CANCELED; /* no nested loop once termination was asked */
  }
  std::vector<unsigned char> bytes;
  ++w->hold;
  int code = guard([&] { return capture_png(w, timeout_ms, bytes); });
  --w->hold;
  {
    /* Functions held back run after this call has returned: the active
     * drain goes on, or this wake-up starts one. */
    std::lock_guard<std::mutex> lock(w->mutex);
    if (w->hold == 0 && (!w->queue.empty() || cancelled(w))) {
      wake_locked(w);
    }
  }
  if (code != CLSW_OK) {
    return code;
  }
  auto *copy = static_cast<unsigned char *>(std::malloc(bytes.size()));
  if (!copy) {
    return CLSW_ERROR_UNSPECIFIED;
  }
  std::memcpy(copy, bytes.data(), bytes.size());
  *data = copy;
  *size = bytes.size();
  return CLSW_OK;
#else
  return CLSW_ERROR_UNSUPPORTED;
#endif
}

void clsw_free(void *data) { std::free(data); }

} // extern "C"
