(defsystem "cl-stack-webview"
  :version "0.0.1"
  :description "System webview natives (WebView2, WKWebView, WebKitGTK), a thin CFFI layer and the helper executable for cl-stack UI backends"
  :author "Nikolai Matiushev"
  :license "MIT"
  :serial t
  :pathname "src"
  :components ((:file "package"))
  :in-order-to ((test-op (test-op "cl-stack-webview/tests"))))

(defsystem "cl-stack-webview/tests"
  :depends-on ("cl-stack-webview" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
