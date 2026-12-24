(defpackage #:cl-stack-webview
  (:use #:cl)
  (:documentation "System webview binding for cl-stack UI backends. Apps do not call it.
Contract: cl-stack docs/capabilities/cl-stack-webview.md.")
  (:export
   ;; conditions
   #:webview-error
   #:webview-library-missing
   #:webview-runtime-missing
   #:webview-call-error
   #:webview-wrong-thread
   #:webview-destroyed
   #:webview-unsupported
   #:webview-error-platform
   #:webview-error-library
   #:webview-error-searched
   #:webview-error-runtime
   #:webview-error-directory
   #:webview-error-operation
   #:webview-error-code
   #:webview-error-message
   #:webview-error-webview
   ;; natives and versions
   #:platform
   #:load-natives
   #:native-library-path
   #:bound-foreign-functions
   #:library-version
   #:runtime-name
   #:runtime-version
   #:check-runtime
   #:*runtime-directory*
   #:webview-features
   ;; helper executable
   #:helper-executable
   #:helper-command
   ;; windows
   #:webview
   #:make-webview
   #:with-webview
   #:webview-alive-p
   #:webview-ui-thread-p
   #:webview-run
   #:webview-terminate
   #:webview-dispatch
   #:webview-set-title
   #:webview-set-size
   #:webview-navigate
   #:webview-capture
   #:webview-destroy))
