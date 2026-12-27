# cl-stack-webview

A native window with the platform's web engine in it, for a Lisp image: the natives (WebView2 on Windows, WebKitGTK on Linux, WKWebView on macOS), a thin CFFI layer and a helper executable that opens such a window in its own process.

It serves `ui-backend-webview`, the webview backend of `ui-protocol` (slice U1 of [ui.md](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/ui.md)). **Apps do not call this binding**: they use `ui-protocol`.

Contract: [cl-stack-webview.md](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/cl-stack-webview.md). The C ABI is [`c/cl_stack_webview.h`](c/cl_stack_webview.h).

```text
ui-backend-webview
   | :in-process                         | :helper (process-protocol)
cl-stack-webview (Lisp, CFFI)        cl-stack-webview-helper (executable)
   | c/cl_stack_webview.h: clsw_*        | same library
libcl-stack-webview  =  webview/webview 0.12.0 (MIT) + the shim in c/
   |
WebView2 (Windows) · WebKitGTK (Linux) · WKWebView (macOS)
```

## Loading

```lisp
(asdf:load-system "cl-stack-webview")
```

That is all. The library is opened by absolute path at ASDF load (asdf-native: `$CL_STACK_WEBVIEW_NATIVE`, `<system>/native/`, `<system>/lib/<os>-<arch>/`), then the web engine is checked. A missing library or engine is an error at load that names the platform and what is missing:

| Condition | Restarts |
|-----------|----------|
| `webview-library-missing` (platform, file name, the paths searched) | `use-value` (a pathname to load), `continue` (load without it; every later call signals) |
| `webview-runtime-missing` (platform, runtime name, directory) | `use-value` (a runtime directory, or NIL for the installed one), `continue` |

`*runtime-directory*` (initial value: the environment variable `CL_STACK_WEBVIEW_RUNTIME`) is NIL for the installed engine, or a directory holding a fixed-version engine (Windows: a WebView2 fixed version folder).

## API

Package `cl-stack-webview`. Depends on `cffi`, `bordeaux-threads`, `float-features`, and `asdf-native` at defsystem time.

### Natives and versions

| Function | Returns |
|----------|---------|
| `(platform)` | the os-arch pair: `"windows-amd64"`, `"linux-amd64"`, `"linux-arm64"`, `"darwin-arm64"` |
| `(native-library-path)` | the pathname of the library that was loaded, or NIL |
| `(load-natives &key directory)` | loads the library; the load-time step |
| `(bound-foreign-functions)` | the C names bound: `clsw_*` functions of the header only |
| `(library-version)` | `"0.12.0"` |
| `(runtime-name)` | `"Microsoft Edge WebView2 Runtime"`, `"WebKitGTK"`, `"WKWebView"` |
| `(runtime-version &key (directory *runtime-directory*))` | the engine's version string; opens no window |
| `(check-runtime)` | `(runtime-version)` with the extra restart `continue`; the load-time step |
| `(webview-features)` | a list of keywords; `:capture` where `webview-capture` works (Windows, Linux) |

### Windows

| Function | Thread | Does |
|----------|--------|------|
| `(make-webview &key url title (width 640) (height 480) debug)` | becomes the UI thread | creates the window, sets title and size (logical pixels), starts loading URL |
| `(webview-run webview)` → T | UI | runs the toolkit loop until `webview-terminate` or until the user closes the window |
| `(webview-terminate webview)` → T, NIL when destroyed | any | makes `webview-run` return; before it, makes the next one return at once |
| `(webview-dispatch webview thunk)` → T | any | queues THUNK for the UI thread |
| `(webview-set-title webview title)` → T | UI | |
| `(webview-set-size webview width height &key (hint :none))` → T | UI | HINT is `:none`, `:min`, `:max` or `:fixed` |
| `(webview-navigate webview url)` → T | UI | starts loading; does not wait |
| `(webview-capture webview &key (timeout 10))` → octets | UI | the page as PNG |
| `(webview-destroy webview)` → NIL | UI | closes the window and frees it; idempotent |
| `(webview-alive-p webview)`, `(webview-ui-thread-p webview)` | any | |
| `(with-webview (var &rest make-webview-args) &body body)` | | make, BODY, destroy on any exit |

Rules:

1. The UI thread is the thread that called `make-webview`; the UI operations signal `webview-wrong-thread` elsewhere. On macOS it must be the initial thread. **On Linux one thread makes every webview of the process** (see below).
2. Thunks dispatched from one thread run in the order they were dispatched, each once, on the UI thread, inside `webview-run`. Thunks still queued at `webview-destroy` are dropped.
3. No thunk runs inside `webview-capture`; thunks that come up meanwhile run after it has returned, order kept.
4. A thunk runs inside a `continue` restart ("return from the dispatched thunk"); a handler bound around `webview-run` sees its conditions. A thunk must not unwind out of `webview-run` any other way: the frames between are C++.
5. Float traps `:invalid :divide-by-zero :overflow :inexact` are masked around creation, the loop, capture, destroy and every thunk.
6. After `webview-run` returns the webview is still alive: destroy it. A webview runs its loop once.
7. After `webview-destroy` every operation signals `webview-destroyed`, except `webview-destroy` and `webview-terminate` (NIL) and the two predicates.
8. No C varargs anywhere in the ABI. 9. Strings cross the FFI as UTF-8.

### Linux: one thread for the life of the process

WebKitGTK belongs to the thread that first used it, for as long as the process lives; WebKit aborts the process when another one makes a web view, also after the first window is gone and after its thread has ended. GTK 3 has the same rule for the thread of `gtk_init`. So:

- The first `make-webview` that finds a display claims its thread. On any other thread `make-webview` signals `webview-wrong-thread` (operation `:create`, `webview-error-webview` NIL) before it calls GTK or WebKit.
- Windows one after the other on that thread work. Keep that thread for windows, and do not end it if another window may follow. A program that cannot promise this uses the helper: its window has a process of its own.
- The binding sees only its own calls. If another library in the process has already started GTK or WebKitGTK, make webviews on that library's thread.
- Once the user has closed the window, `webview-set-title`, `webview-set-size` and `webview-capture` signal `webview-call-error` (invalid state).

`webview-capture` on Linux is WebKit's snapshot of the visible page. Before the first page has come it waits for it. After a resize it waits up to half a second for the window to have the new size. TIMEOUT ends the wait in every case, also when a server never answers or a script never returns.

Other conditions (all `webview-error`): `webview-call-error` (operation keyword, `CLSW_ERROR_` code, message; also a capture that timed out or was cancelled by termination), `webview-unsupported` (`webview-capture` where `:capture` is not a feature).

### Helper

| Function | Returns |
|----------|---------|
| `(helper-executable)` | the pathname of the helper, beside the library |
| `(helper-command url &key title width height token-field token-stdin debug)` | the argument list to launch it, program first. There is no token argument |

## The helper executable

```text
cl-stack-webview-helper --url URL [--title TITLE] [--width N] [--height N]
                        [--token-field NAME] [--token-stdin] [--debug]
cl-stack-webview-helper --version
```

- `--url` must be `http` on `127.0.0.1`, `localhost` or `[::1]`; anything else is refused.
- The token never comes in the arguments. It comes from the environment variable `CL_STACK_WEBVIEW_TOKEN` or, with `--token-stdin`, from the first line of standard input (32 to 512 characters of `[A-Za-z0-9_-]`). `NAME=TOKEN` is appended to the URL's query (`--token-field`, default `token-gate`). The helper removes the variable from its environment and never prints a token.
- The runtime directory comes from `CL_STACK_WEBVIEW_RUNTIME`.
- Standard output, one LF-terminated line each: `ready <library-version> <runtime-version>`, then one reply per command, `closed` when the user closed the window.
- Standard input, one command per line:

| Command | Reply |
|---------|-------|
| `title <text>` | `ok title` |
| `size <width> <height>` | `ok size` |
| `capture <absolute file>` | `ok capture <bytes>` (a PNG file is written) |
| `close` | `ok close`, then exit 0 |
| anything else | `error <word> unknown command` |

- End of file on standard input closes the window; exit 0.
- Exit codes: 0 normal end, 2 usage error, 3 the web engine is missing, 4 the window could not be created. Codes 2 and 3 are decided before any window opens, with nothing on standard output.
- It binds no function into the page and evaluates no script.

## Building the natives

Nothing prebuilt from a third party is downloaded or run. The scripts download the pinned inputs, check size and SHA-256, stop on a mismatch, compile, and write the library and the helper into `lib/<os>-<arch>/` (or `$DEST_DIR`). Nothing is installed.

```powershell
.\scripts\build-webview.ps1      # Windows: MSVC (found with vswhere), x64, /MT
```

```sh
./scripts/build-webview.sh       # Linux: libgtk-3-dev libwebkit2gtk-4.1-dev pkg-config; macOS: Xcode tools
```

| Input | Where from | Version | Size (bytes) | SHA-256 |
|-------|-----------|---------|--------------|---------|
| webview/webview source | `https://github.com/webview/webview/archive/refs/tags/0.12.0.tar.gz` (tag `0.12.0`, commit `3ab4b5d722438fc8a13e6ca830c5e2372d19a01d`) | 0.12.0 | 165487 | `e2c8d0bed3fcd13e624074448b7d3b1d0b0d03546a15839f17ee0013f2cba1db` |
| WebView2 SDK (Windows only) | `https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.4402.50/microsoft.web.webview2.1.0.4402.50.nupkg` (Microsoft's NuGet package `Microsoft.Web.WebView2`) | 1.0.4402.50 | 9837338 | `ce932a5fc2e49a050839434eec3d31f8ff0b7cb8e2ffcc79cb541b256f4b1f2b` |

- From the WebView2 package only the headers and `WebView2LoaderStatic.lib` are used; the loader is linked in, no `WebView2Loader.dll` is shipped. The WebView2 **runtime** (Evergreen) is part of Windows 11 and current Windows 10 and is not shipped here.
- webview/webview is compiled with `WEBVIEW_STATIC`, `WEBVIEW_MSWEBVIEW2_BUILTIN_IMPL=0`, `WEBVIEW_MSWEBVIEW2_EXPLICIT_LINK=0`.
- The library exports only the `clsw_*` functions of the header; the scripts check it.

| File | Windows | Linux | macOS |
|------|---------|-------|-------|
| the library | `cl-stack-webview.dll` | `libcl-stack-webview.so` | `libcl-stack-webview.dylib` |
| the helper | `cl-stack-webview-helper.exe` | `cl-stack-webview-helper` | `cl-stack-webview-helper` |

## Versioning

The system version is the webview/webview version plus a package revision: `0.12.0.N`. `(library-version)` is the first three parts.

## Tests

```sh
cl-repo test --system cl-stack-webview
```

Rove, 32 tests. Tests that open a window are opt-in: set `CL_STACK_WEBVIEW_WINDOW_TESTS` (not empty, not `0`) in a desktop session, or on Linux under a virtual display (`xvfb-run`, with `GDK_BACKEND=x11` and no `WAYLAND_DISPLAY`); otherwise they are skipped with that reason. Every window a test opens is destroyed by the test.

On Linux with SBCL 2.5.2, `helper-refuses-bad-arguments` can fail with `Memory fault at (nil) (pc=(nil), ...)`, where `sp` is `fp` - 8. That is a fault in SBCL, not in this library: a child process ended during a garbage collection ([process-backend-uiop#82](https://github.com/egao1980/process-backend-uiop/issues/82)). `pc` can also be a wrong heap address. By its source SBCL 2.5.8 has the fix; 2.6.11 was run and did not show the fault.

## Platforms (0.12.0.3)

| | Windows amd64 | Linux amd64, arm64 | macOS arm64 |
|---|---|---|---|
| Library, helper, load, versions, conditions | yes | yes | yes |
| `webview-capture`, the helper's `capture` | yes | yes | not yet (`:capture` is not a feature) |
| Window tests | yes | yes, on amd64, under Xvfb | wait for capture and an initial-thread runner |

Linux: up to 0.12.0.2 no window opened. webview/webview 0.12.0 reports an error for every size on GTK, so the helper ended with code 4 and `make-webview` signalled.

## License

MIT (see [LICENSE](LICENSE)). Third-party notices and the pins: [NOTICE](NOTICE).
