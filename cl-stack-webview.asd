(defsystem "cl-stack-webview"
  :version "0.12.0.3"
  :description "System webview natives (WebView2, WKWebView, WebKitGTK), a thin CFFI layer and the helper executable for cl-stack UI backends"
  :author "Nikolai Matiushev"
  :license "MIT"
  :defsystem-depends-on ("asdf-native")
  :depends-on ("cffi" "bordeaux-threads" "float-features")
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "conditions")
               ;; $CL_STACK_WEBVIEW_NATIVE, native/ (overlay), lib/<os>-<arch>/ (checkout).
               ;; :optional: a missing library is a warning here and then, in "load",
               ;; the error WEBVIEW-LIBRARY-MISSING with USE-VALUE and CONTINUE.
               (:native-library "cl-stack-webview" :env "CL_STACK_WEBVIEW_NATIVE" :optional t)
               (:file "ffi")
               (:file "natives")
               (:file "window")
               (:file "helper")
               ;; The load-time steps: LOAD-NATIVES, then CHECK-RUNTIME.
               (:file "load"))
  :in-order-to ((test-op (test-op "cl-stack-webview/tests"))))

(defsystem "cl-stack-webview/tests"
  :depends-on ("cl-stack-webview"
               (:version "rove" "0.15.1")
               (:version "rove-fixtures" "0.1.2")
               "cffi"
               "bordeaux-threads"
               "usocket"
               (:version "process-protocol" "0.14.0")
               (:version "process-backend-uiop" "0.6.0")
               (:version "http-server-protocol" "0.9.0")
               (:version "http-server-backend-hunchentoot" "0.6.3"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "support")
               (:file "natives-test")
               (:file "conditions-test")
               (:file "window-test")
               (:file "linux-test")
               (:file "helper-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
