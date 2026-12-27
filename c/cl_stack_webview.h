/*
 * cl_stack_webview.h: the C ABI of the cl-stack-webview shim library.
 *
 * This header is the specification of the shim. The library is built from
 * webview/webview (MIT) at the pinned tag plus the shim source in this
 * directory; it exports only the functions declared here. The Lisp layer
 * binds these functions and nothing else. There is no variadic function in
 * this ABI and there must never be one (tests/natives-test.lisp reads this
 * file).
 *
 * Contract: cl-stack docs/capabilities/cl-stack-webview.md.
 *
 * Conventions:
 * - Strings are UTF-8, NUL terminated. Strings returned are static and are
 *   not freed by the caller.
 * - Every function returning int returns CLSW_OK (0) or a negative error.
 * - "UI thread" is the thread that called clsw_create for that webview.
 *   Only clsw_dispatch and clsw_terminate may be called from other threads.
 * - Nothing here binds a function into the page or evaluates script in it.
 */
#ifndef CL_STACK_WEBVIEW_H
#define CL_STACK_WEBVIEW_H

#include <stddef.h>

#if defined(_WIN32)
#if defined(CLSW_BUILD)
#define CLSW_API __declspec(dllexport)
#else
#define CLSW_API __declspec(dllimport)
#endif
#else
#define CLSW_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Bumped on any incompatible change of this file. */
#define CLSW_ABI_VERSION 1

/* Error codes. -1 to -5 are webview/webview's webview_error_t values. */
#define CLSW_OK 0
#define CLSW_ERROR_UNSPECIFIED -1
#define CLSW_ERROR_INVALID_ARGUMENT -2
#define CLSW_ERROR_INVALID_STATE -3
#define CLSW_ERROR_CANCELED -4
#define CLSW_ERROR_MISSING_RUNTIME -5
#define CLSW_ERROR_UNSUPPORTED -100
#define CLSW_ERROR_TIMEOUT -101
#define CLSW_ERROR_WRONG_THREAD -102

/* Size hints of clsw_set_size (webview_hint_t). */
#define CLSW_HINT_NONE 0
#define CLSW_HINT_MIN 1
#define CLSW_HINT_MAX 2
#define CLSW_HINT_FIXED 3

/* Bits of clsw_features. */
#define CLSW_FEATURE_CAPTURE 1

typedef struct clsw_webview clsw_webview;

/* A dispatched function. It is called once, on the UI thread. */
typedef void (*clsw_dispatch_fn)(void *arg);

/* CLSW_ABI_VERSION the library was built with. */
CLSW_API int clsw_abi_version(void);

/* The webview/webview version the library was built from: "0.12.0". */
CLSW_API const char *clsw_library_version(void);

/* The name of the system web engine, for messages:
 * "Microsoft Edge WebView2 Runtime", "WebKitGTK", "WKWebView". */
CLSW_API const char *clsw_runtime_name(void);

/* A bit set of CLSW_FEATURE_ values this build supports. */
CLSW_API int clsw_features(void);

/*
 * Write the version of the installed web engine into buffer.
 * runtime_directory is NULL (the platform's discovery; on Windows the
 * Evergreen WebView2 runtime) or a directory holding a fixed-version engine.
 * Returns CLSW_ERROR_MISSING_RUNTIME when there is no usable engine there,
 * CLSW_ERROR_INVALID_ARGUMENT when the buffer is too small. Opens no window.
 */
CLSW_API int clsw_runtime_version(const char *runtime_directory, char *buffer,
                                  size_t size);

/*
 * Create a top-level window with a web view; the calling thread becomes its
 * UI thread. debug non-zero enables the engine's developer tools.
 * runtime_directory as for clsw_runtime_version. On success *out is the new
 * webview. Returns CLSW_ERROR_MISSING_RUNTIME without opening a window when
 * the engine is missing.
 *
 * Linux: WebKitGTK is used from one thread for the life of the process, the
 * thread of the first clsw_create that found a display. On any other thread
 * this returns CLSW_ERROR_WRONG_THREAD, before any call of GTK or WebKit,
 * also after the first webview was destroyed or its thread has ended.
 * Webviews made one after the other on that thread work.
 */
CLSW_API int clsw_create(int debug, const char *runtime_directory,
                         clsw_webview **out);

/* Close the window and free the webview. UI thread. Functions dispatched
 * and not yet called are dropped. */
CLSW_API int clsw_destroy(clsw_webview *w);

/* Run the toolkit loop on the UI thread until clsw_terminate, or until the
 * user closes the window. */
CLSW_API int clsw_run(clsw_webview *w);

/* Make clsw_run return. Any thread. Called before clsw_run, it makes the
 * next clsw_run return at once. */
CLSW_API int clsw_terminate(clsw_webview *w);

/* Queue fn(arg) for the UI thread. Any thread. Calls from one thread are
 * run in the order they were made. */
CLSW_API int clsw_dispatch(clsw_webview *w, clsw_dispatch_fn fn, void *arg);

/* UI thread. Linux: CLSW_ERROR_INVALID_STATE once the user has closed the
 * window; clsw_set_size the same. */
CLSW_API int clsw_set_title(clsw_webview *w, const char *title);

/* UI thread. Width and height are logical pixels. hint is a CLSW_HINT_. */
CLSW_API int clsw_set_size(clsw_webview *w, int width, int height, int hint);

/* UI thread. Start loading url; does not wait for the page. */
CLSW_API int clsw_navigate(clsw_webview *w, const char *url);

/*
 * Capture what the web view shows as a PNG. UI thread. Blocks, running the
 * toolkit loop, until the image is ready or timeout_ms passed
 * (CLSW_ERROR_TIMEOUT). On success *data points to *size bytes that the
 * caller frees with clsw_free. The time limit also holds when the page never
 * paints. CLSW_ERROR_CANCELED when the loop was terminated meanwhile (the termination stays in effect).
 * CLSW_ERROR_UNSUPPORTED on a build without CLSW_FEATURE_CAPTURE.
 */
CLSW_API int clsw_capture_png(clsw_webview *w, int timeout_ms,
                              unsigned char **data, size_t *size);

/* Free a buffer returned by clsw_capture_png. NULL is allowed. */
CLSW_API void clsw_free(void *data);

#ifdef __cplusplus
}
#endif

#endif /* CL_STACK_WEBVIEW_H */
