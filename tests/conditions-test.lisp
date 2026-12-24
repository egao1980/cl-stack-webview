(in-package #:cl-stack-webview/tests)

;;; Conditions and restarts. None of these opens a window.

(deftest condition-types
  (ok (subtypep 'webview-error 'error))
  (dolist (type '(webview-library-missing webview-runtime-missing webview-call-error
                  webview-wrong-thread webview-destroyed webview-unsupported))
    (ok (subtypep type 'webview-error) (string-downcase type)))
  (testing "a missing library is reported with the platform and the file"
    (let* ((condition (make-condition 'webview-library-missing
                                      :platform "linux-arm64"
                                      :library "libcl-stack-webview.so"
                                      :searched (list #p"/opt/overlay/libcl-stack-webview.so")))
           (report (princ-to-string condition)))
      (ok (search "linux-arm64" report))
      (ok (search "libcl-stack-webview.so" report))
      (ok (equal (webview-error-searched condition)
                 (list #p"/opt/overlay/libcl-stack-webview.so")))))
  (testing "a missing runtime is reported with the platform and the runtime"
    (let* ((condition (make-condition 'webview-runtime-missing
                                      :platform "windows-amd64"
                                      :runtime "Microsoft Edge WebView2 Runtime"))
           (report (princ-to-string condition)))
      (ok (search "windows-amd64" report))
      (ok (search "Microsoft Edge WebView2 Runtime" report))
      (ok (null (webview-error-directory condition))))))

(deftest library-missing
  (with-fixture (directory empty-directory)
    (let ((loaded (native-library-path)))
      (ok (pathnamep loaded))
      (ok (signals (load-natives :directory directory) 'webview-library-missing))
      (testing "the condition names the platform, the file and where it looked"
        (let ((condition (handler-case (load-natives :directory directory)
                           (webview-library-missing (c) c))))
          (ok (typep condition 'webview-library-missing))
          (when (typep condition 'webview-library-missing)
            (ok (equal (webview-error-platform condition) (platform)))
            (ok (and (stringp (webview-error-library condition))
                     (search "cl-stack-webview" (webview-error-library condition))))
            (ok (consp (webview-error-searched condition)))
            (ok (every (lambda (path) (uiop:subpathp path directory))
                       (webview-error-searched condition)))
            (let ((report (princ-to-string condition)))
              (ok (search (platform) report))
              (ok (search (webview-error-library condition) report))))))
      (testing "both restarts are offered"
        (let ((offered nil))
          (handler-case
              (handler-bind ((webview-library-missing
                               (lambda (c)
                                 (setf offered (list (and (find-restart 'use-value c) t)
                                                     (and (find-restart 'continue c) t))))))
                (load-natives :directory directory))
            (webview-library-missing () nil))
          (ok (equal offered '(t t)))))
      (testing "continue goes on without the library"
        (ok (null (handler-bind ((webview-library-missing #'continue))
                    (load-natives :directory directory)))))
      (testing "use-value loads the library from the pathname given"
        (ok (equal loaded
                   (handler-bind ((webview-library-missing
                                    (lambda (c) (use-value loaded c))))
                     (load-natives :directory directory))))
        (ok (equal loaded (native-library-path)))))))

(deftest runtime-directory-default
  (let ((value (uiop:getenv "CL_STACK_WEBVIEW_RUNTIME")))
    (if (and value (string/= value ""))
        (skip "CL_STACK_WEBVIEW_RUNTIME is set in this environment")
        (ok (null *runtime-directory*)))))

(deftest runtime-missing
  (on-windows-os ("elsewhere the web engine is a link-time dependency of the library: its absence is a load failure")
    (with-fixture (directory empty-directory)
      (let ((installed (runtime-version)))
        (ok (stringp installed))
        (ok (signals (runtime-version :directory directory) 'webview-runtime-missing))
        (testing "the condition names the platform, the runtime and the directory"
          (let ((condition (handler-case (runtime-version :directory directory)
                             (webview-runtime-missing (c) c))))
            (ok (typep condition 'webview-runtime-missing))
            (when (typep condition 'webview-runtime-missing)
              (ok (equal (webview-error-platform condition) (platform)))
              (ok (equal (webview-error-runtime condition) (runtime-name)))
              (ok (equal (webview-error-directory condition) directory))
              (let ((report (princ-to-string condition)))
                (ok (search (platform) report))
                (ok (search "WebView2" report))))))
        (testing "use-value retries with another directory; NIL is the installed runtime"
          (ok (equal installed
                     (handler-bind ((webview-runtime-missing
                                      (lambda (c) (use-value nil c))))
                       (runtime-version :directory directory)))))
        (testing "*runtime-directory* is the default directory"
          (let ((*runtime-directory* directory))
            (ok (signals (runtime-version) 'webview-runtime-missing))))
        (testing "check-runtime, the load-time check, also offers continue"
          (ok (equal installed (check-runtime)))
          (let ((*runtime-directory* directory))
            (ok (signals (check-runtime) 'webview-runtime-missing))
            (ok (null (handler-bind ((webview-runtime-missing #'continue))
                        (check-runtime))))
            (ok (equal installed
                       (handler-bind ((webview-runtime-missing
                                        (lambda (c) (use-value nil c))))
                         (check-runtime))))))))))
