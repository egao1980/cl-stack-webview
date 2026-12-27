(in-package #:cl-stack-webview/tests)

;;; The binding tests of the UI brief: the library loads from the overlay at
;;; ASDF load, the version matches, no variadic prototype is bound. None of
;;; these opens a window.

(deftest library-is-loaded-at-asdf-load
  (testing "the shim's symbols resolve before any API call"
    (ok (cffi:foreign-symbol-pointer "clsw_abi_version")))
  (let ((path (native-library-path)))
    (ok (pathnamep path))
    (ok (uiop:absolute-pathname-p path))
    (ok (probe-file path))
    (testing "it comes from this system's overlay (or the override directory)"
      (let* ((root (truename (asdf:system-source-directory "cl-stack-webview")))
             (override (uiop:getenv "CL_STACK_WEBVIEW_NATIVE"))
             (directories
               (remove nil
                       (list (and override (string/= override "")
                                  (uiop:ensure-directory-pathname override))
                             (merge-pathnames "native/" root)
                             (merge-pathnames (format nil "lib/~A/" (platform)) root)))))
        (ok (some (lambda (directory) (uiop:subpathp path directory)) directories))))))

(deftest platform-names-os-and-architecture
  (let ((platform (platform)))
    (ok (stringp platform))
    (ok (member platform
                '("windows-amd64" "linux-amd64" "linux-arm64" "darwin-arm64" "darwin-amd64")
                :test #'string=))
    (ok (eq (and (uiop:os-windows-p) t)
            (and (eql 0 (search "windows-" platform)) t)))))

(deftest versions
  (testing "the library is the pinned webview/webview release"
    (ok (equal (library-version) "0.12.0")))
  (testing "the system version is the library version plus a package revision"
    (let ((version (asdf:component-version (asdf:find-system "cl-stack-webview"))))
      (ok (eql 0 (search "0.12.0." version)))
      (ok (> (length version) 7))
      (ok (every #'digit-char-p (subseq version 7)))))
  (testing "the installed web engine reports a version"
    (let ((version (runtime-version)))
      (ok (stringp version))
      (ok (and (stringp version)
               (plusp (length version))
               (digit-char-p (char version 0))
               (find #\. version)))))
  (testing "the web engine has a name"
    (let ((name (runtime-name)))
      (ok (and (stringp name) (plusp (length name))))
      (on-windows-os ("the WebView2 name is checked on Windows only")
        (ok (search "WebView2" name))))))

(defun header-text ()
  (uiop:read-file-string
   (asdf:system-relative-pathname "cl-stack-webview" "c/cl_stack_webview.h")))

(defun prototype (name header)
  "The text of HEADER from NAME( to the next closing parenthesis, or NIL."
  (let ((start (search (concatenate 'string name "(") header)))
    (when start
      (let ((end (position #\) header :start start)))
        (when end (subseq header start (1+ end)))))))

(deftest no-variadic-prototype-is-bound
  (let ((names (bound-foreign-functions))
        (header (header-text)))
    (ok (and (consp names) (every #'stringp names)))
    (ok (= (length names) (length (remove-duplicates names :test #'string=))))
    (ok (null (search "..." header)) "the ABI header declares no variadic function")
    (dolist (required '("clsw_create" "clsw_destroy" "clsw_run" "clsw_terminate"
                        "clsw_dispatch" "clsw_set_title" "clsw_set_size"
                        "clsw_navigate" "clsw_capture_png" "clsw_runtime_version"
                        "clsw_library_version"))
      (ok (member required names :test #'string=) required))
    (dolist (name names)
      (testing name
        (ok (eql 0 (search "clsw_" name)) "only the shim ABI is bound")
        (ok (cffi:foreign-symbol-pointer name) "the library exports it")
        (let ((prototype (prototype name header)))
          (ok prototype "the ABI header declares it")
          (ok (and prototype (null (search "..." prototype))) "its prototype is not variadic"))))
    (testing "nothing binds a function into the page or evaluates script"
      (ok (notany (lambda (name)
                    (or (search "bind" name) (search "eval" name) (search "init" name)))
                  names))
      (dolist (symbol '("webview_bind" "webview_eval" "webview_init" "webview_return"))
        (ng (cffi:foreign-symbol-pointer symbol) symbol)))))

(deftest features
  (let ((features (webview-features)))
    (ok (listp features))
    (ok (every #'keywordp features))
    (on-windows-os ("capture is required on Windows only; elsewhere it is a follow-up")
      (ok (member :capture features)))))

(deftest helper-executable-is-in-the-overlay
  (let ((helper (helper-executable))
        (library (native-library-path)))
    (ok (pathnamep helper))
    (ok (uiop:absolute-pathname-p helper))
    (ok (probe-file helper))
    #-(or windows win32)
    (ok (zerop (nth-value 2 (uiop:run-program (list "test" "-x" (uiop:native-namestring helper))
                                              :ignore-error-status t)))
        "the helper has its execute bit (#4)")
    (ok (equal (pathname-name helper) "cl-stack-webview-helper"))
    (ok (equal (uiop:pathname-directory-pathname helper)
               (uiop:pathname-directory-pathname library))
        "the helper sits beside the library")))

(deftest helper-command-builds-the-argument-list
  (let ((program (helper-program)))
    (ok (equal (helper-command "http://127.0.0.1:8080/")
               (list program "--url" "http://127.0.0.1:8080/")))
    (ok (equal (helper-command "http://127.0.0.1:8080/app" :title "Inspector" :width 800
                               :height 600 :token-field "gate" :token-stdin t :debug t)
               (list program "--url" "http://127.0.0.1:8080/app" "--title" "Inspector"
                     "--width" "800" "--height" "600" "--token-field" "gate"
                     "--token-stdin" "--debug")))
    (testing "there is no way to pass a token in the arguments"
      (ok (signals (helper-command "http://127.0.0.1:8080/" :token *token*) 'error)))))
