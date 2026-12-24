(in-package #:cl-stack-webview/tests)

;;; The helper executable. The first three tests open no window: the helper
;;; must refuse before it creates one. The last two are opt-in.

(deftest helper-version
  (multiple-value-bind (code out err) (run-helper '("--version"))
    (declare (ignore err))
    (ok (eql code 0))
    (ok (equal (string-trim '(#\Space #\Return #\Newline) out) (library-version)))))

(defparameter *refused-arguments*
  `(("no --url" ())
    ("a token option" ("--url" "http://127.0.0.1:9/" "--token" ,*token*))
    ("a token option with =" ("--url" "http://127.0.0.1:9/" ,(concatenate 'string "--token=" *token*)))
    ("an unknown option" ("--url" "http://127.0.0.1:9/" "--bind" "f"))
    ("a host that is not loopback" ("--url" "http://example.com/"))
    ("a host that only starts like loopback" ("--url" "http://127.0.0.1.example.com/"))
    ("userinfo before another host" ("--url" "http://127.0.0.1:80@example.com/"))
    ("https" ("--url" "https://127.0.0.1:9/"))
    ("a file URL" ("--url" "file:///etc/hosts"))
    ("a zero width" ("--url" "http://127.0.0.1:9/" "--width" "0"))
    ("a height that is not a number" ("--url" "http://127.0.0.1:9/" "--height" "tall"))
    ("a token field with a space" ("--url" "http://127.0.0.1:9/" "--token-field" "a b"))
    ("an option without its value" ("--url")))
  "(description arguments): each is refused with exit code 2 before a window opens.")

(deftest helper-refuses-bad-arguments
  (loop for (description arguments) in *refused-arguments*
        do (testing description
             (multiple-value-bind (code out err) (run-helper arguments)
               (ok (eql code 2))
               (ok (equal out "") "nothing on standard output")
               (ok (plusp (length err)) "a message on standard error")
               (ok (null (search *token* err)) "the message does not repeat a token"))))
  (testing "a malformed token in the environment"
    (multiple-value-bind (code out err)
        (run-helper '("--url" "http://127.0.0.1:9/")
                    :env '(("CL_STACK_WEBVIEW_TOKEN" . "too short!")))
      (ok (eql code 2))
      (ok (equal out ""))
      (ok (null (search "too short!" err)) "the message does not repeat the token")))
  (testing "--token-stdin with nothing on standard input"
    (ok (eql 2 (run-helper '("--url" "http://127.0.0.1:9/" "--token-stdin"))))))

(deftest helper-missing-runtime
  (on-windows-os ("elsewhere the web engine is a link-time dependency of the helper")
    (with-fixture (directory empty-directory)
      (multiple-value-bind (code out err)
          (run-helper '("--url" "http://127.0.0.1:9/")
                      :env (list (cons "CL_STACK_WEBVIEW_RUNTIME"
                                       (uiop:native-namestring directory))))
        (ok (eql code 3))
        (ok (equal out ""))
        (ok (search "WebView2" err) "standard error names the runtime")
        (ok (search (platform) err) "and the platform")))))

(defmacro with-helper ((process in lines command &key env) &body body)
  "Launch the helper, run BODY, kill the helper if it is still alive."
  `(let* ((,process (stack-process:launch ,command :env ,env))
          (,in (stack-process:stdin ,process))
          (,lines (start-line-reader (stack-process:stdout ,process))))
     (unwind-protect (progn ,@body)
       (when (stack-process:alive-p ,process)
         (stack-process:kill ,process)))))

(defun exit-code-within (process seconds)
  "The helper's exit code, or :still-running after SECONDS."
  (if (wait-until (lambda () (not (stack-process:alive-p process))) :timeout seconds)
      (stack-process:wait process :timeout 5)
      :still-running))

(deftest helper-shows-the-url-and-exits-when-stdin-closes
  (when-windows-allowed
    (with-fixture (directory empty-directory)
      (with-page-server (port requests)
        (let* ((url (format nil "http://127.0.0.1:~D/page?x=1" port))
               (command (helper-command url :title "cl-stack-webview helper test"
                                            :width 420 :height 320))
               (png (merge-pathnames "capture.png" directory)))
          (ok (notany (lambda (argument) (search *token* argument)) command)
              "the token is not in the arguments")
          (with-helper (process in lines command
                        :env (list (cons "CL_STACK_WEBVIEW_TOKEN" *token*)))
            (testing "it says ready with the library and runtime versions"
              (ok (equal (next-line lines)
                         (format nil "ready ~A ~A" (library-version) (runtime-version)))))
            (testing "it loads the URL with the token added to the query"
              (ok (wait-until (lambda () (assoc "/page" (funcall requests) :test #'equal))))
              (ok (equal (cdr (assoc "/page" (funcall requests) :test #'equal))
                         (format nil "x=1&token-gate=~A" *token*))))
            (testing "title and size"
              (send-line in "title A new helper title")
              (ok (equal (next-line lines) "ok title"))
              (send-line in "size 500 350")
              (ok (equal (next-line lines) "ok size")))
            (testing "capture writes a PNG file"
              (send-line in (format nil "capture ~A" (uiop:native-namestring png)))
              (let ((reply (next-line lines)))
                (ok (and (stringp reply) (eql 0 (search "ok capture " reply))))
                (ok (probe-file png))
                (when (probe-file png)
                  (let ((octets (read-octets png)))
                    (ok (png-p octets))
                    (ok (equal reply (format nil "ok capture ~D" (length octets))))))))
            (testing "an unknown command is answered and the helper goes on"
              (send-line in "bind f")
              (ok (equal (next-line lines) "error bind unknown command"))
              (ok (stack-process:alive-p process)))
            (testing "it exits with code 0 when its standard input closes"
              (close in)
              (ok (eql 0 (exit-code-within process 15))))))))))

(deftest helper-token-on-stdin-and-close-command
  (when-windows-allowed
    (with-page-server (port requests)
      (let ((command (helper-command (format nil "http://127.0.0.1:~D/" port)
                                     :title "cl-stack-webview helper stdin test"
                                     :width 320 :height 240
                                     :token-field "gate" :token-stdin t)))
        (with-helper (process in lines command)
          (send-line in *token*)
          (ok (equal (next-line lines)
                     (format nil "ready ~A ~A" (library-version) (runtime-version))))
          (testing "the token from standard input goes into the named field"
            (ok (wait-until (lambda () (assoc "/" (funcall requests) :test #'equal))))
            (ok (equal (cdr (assoc "/" (funcall requests) :test #'equal))
                       (format nil "gate=~A" *token*))))
          (testing "close answers and ends the helper with code 0"
            (send-line in "close")
            (ok (equal (next-line lines) "ok close"))
            (ok (eql 0 (exit-code-within process 15)))))))))
