(defsystem "cl-stack-webview"
  :version "0.12.0.1"
  :description "System webview natives (WebView2, WKWebView, WebKitGTK), a thin CFFI layer and the helper executable for cl-stack UI backends"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("cffi" "bordeaux-threads" "float-features")
  :serial t
  :pathname "src"
  ;; Contract stub. The implementation adds :defsystem-depends-on ("asdf-native"), the
  ;; (:native-library "cl-stack-webview" :env "CL_STACK_WEBVIEW_NATIVE") component and the
  ;; files after it (docs/capabilities/cl-stack-webview.md in cl-stack, \"Loading\").
  :components ((:file "package")
               (:file "conditions")
               (:file "api"))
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
               (:file "helper-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
