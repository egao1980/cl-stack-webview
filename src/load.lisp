(in-package #:cl-stack-webview)

;;; The load-time steps. The asdf-native component before these files has
;;; opened the library by absolute path, or warned that it is missing. A
;;; missing library or web engine is an error at load that names the platform
;;; and what is missing (WEBVIEW-LIBRARY-MISSING, WEBVIEW-RUNTIME-MISSING),
;;; each with USE-VALUE and CONTINUE.

(when (load-natives)
  (check-runtime))
