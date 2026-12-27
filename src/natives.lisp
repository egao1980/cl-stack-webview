(in-package #:cl-stack-webview)

;;; Loading the library, the web engine check, versions. The two load-time
;;; steps (LOAD-NATIVES, CHECK-RUNTIME) are exported so tests can run them;
;;; src/load.lisp calls them when the system loads.

(defvar *runtime-directory*
  (let ((value (uiop:getenv "CL_STACK_WEBVIEW_RUNTIME")))
    (and value
         (string/= value "")
         (uiop:parse-native-namestring value :ensure-directory t)))
  "NIL: the platform finds the installed web engine. A pathname: a directory
holding a fixed-version engine (Windows: a WebView2 fixed version folder).
Its initial value is the environment variable CL_STACK_WEBVIEW_RUNTIME.")

(defvar *native-library-path* nil
  "The truename of the library that was opened, or NIL.")

(defun platform ()
  "The os-arch pair of this host, as asdf-native names overlays: \"windows-amd64\"."
  (asdf-native:host-pair))

(defun native-library-path ()
  "The absolute pathname of the library that was loaded, or NIL after CONTINUE."
  *native-library-path*)

(defun bound-foreign-functions ()
  "The C names the binding binds: clsw_ functions of c/cl_stack_webview.h only."
  (copy-list *bound-foreign-functions*))

(defun read-value (prompt)
  "For a restart's :INTERACTIVE: one evaluated form from *QUERY-IO*, as a list."
  (format *query-io* "~&~A: " prompt)
  (finish-output *query-io*)
  (list (eval (read *query-io*))))

;;; The library

(defun native-component ()
  "The asdf-native component of the system definition."
  (asdf:find-component (asdf:find-system "cl-stack-webview") "cl-stack-webview"))

(defun library-missing (searched &optional library)
  (error 'webview-library-missing
         :platform (platform)
         :library (or library
                      (first (asdf-native:native-library-names (native-component))))
         :searched searched))

(defun open-natives (pathname searched)
  "Open the library file PATHNAME by its truename and adopt it. Its truename."
  (let ((truename (and pathname (uiop:file-exists-p pathname))))
    (unless truename
      (library-missing searched))
    (handler-case (cffi:load-foreign-library truename)
      (cffi:load-foreign-library-error ()
        ;; The file is there and the dynamic linker refused it. On Unix the
        ;; web engine is a link-time dependency of the library, so that is
        ;; what is missing; the library itself cannot be asked for its name.
        (if (uiop:os-windows-p)
            (library-missing (list truename) (file-namestring truename))
            (error 'webview-runtime-missing
                   :platform (platform)
                   :runtime (if (uiop:os-macosx-p) "WKWebView" "WebKitGTK")
                   :directory nil))))
    (unless (eql (%abi-version) +abi-version+)
      ;; Another ABI: not the library of this binding.
      (library-missing (list truename) (file-namestring truename)))
    (setf *native-library-path* truename)))

(defun load-natives (&key directory)
  "Load the native library and return its pathname. With DIRECTORY only that
directory is searched; otherwise the asdf-native search path is
($CL_STACK_WEBVIEW_NATIVE, native/, lib/<os>-<arch>/). This is the load-time
step. Signals WEBVIEW-LIBRARY-MISSING with the restarts USE-VALUE (a pathname
to load instead) and CONTINUE (go on without the library: NIL). A search that
fails leaves a library that is already loaded as it was."
  (let* ((component (native-component))
         (names (asdf-native:native-library-names component))
         (directories (if directory
                          (list (uiop:ensure-directory-pathname directory))
                          (asdf-native:search-directories component)))
         (searched (loop for dir in directories
                         append (loop for name in names
                                      collect (merge-pathnames name dir))))
         (found (or (and (null directory)
                         (asdf-native:native-library-loaded-path component))
                    (find-if #'uiop:file-exists-p searched))))
    (loop
      (restart-case (return (open-natives found searched))
        (use-value (pathname)
          :report "Load the library from another pathname."
          :interactive (lambda () (read-value "Pathname of the library"))
          (setf found (pathname pathname)
                searched (list (pathname pathname))))
        (continue ()
          :report "Go on without the native library."
          (return nil))))))

(defun ensure-natives ()
  "The library is loaded, or this signals WEBVIEW-LIBRARY-MISSING: first with
LOAD-NATIVES' restarts, then, when the caller continued, without any."
  (or *native-library-path*
      (load-natives)
      (library-missing
       (let ((component (native-component)))
         (loop for dir in (asdf-native:search-directories component)
               append (loop for name in (asdf-native:native-library-names component)
                            collect (merge-pathnames name dir)))))))

;;; Versions

(defun library-version ()
  "The webview/webview version the library was built from: \"0.12.0\"."
  (ensure-natives)
  (%library-version))

(defun runtime-name ()
  "The name of the system web engine: \"Microsoft Edge WebView2 Runtime\"."
  (ensure-natives)
  (%runtime-name))

(defun webview-features ()
  "A list of keywords. :CAPTURE when WEBVIEW-CAPTURE works on this platform."
  (ensure-natives)
  (when (logtest +feature-capture+ (%features))
    (list :capture)))

;;; Return codes. No status code leaves this file: every native call's result
;;; goes through CHECK-CODE.

(defun check-code (operation code &key directory)
  "T when CODE is CLSW_OK. CLSW_ERROR_MISSING_RUNTIME signals
WEBVIEW-RUNTIME-MISSING for DIRECTORY, CLSW_ERROR_WRONG_THREAD (only :CREATE
gets it) WEBVIEW-WRONG-THREAD, any other code WEBVIEW-CALL-ERROR."
  (cond ((zerop code) t)
        ((= code +error-missing-runtime+)
         (error 'webview-runtime-missing
                :platform (platform) :runtime (runtime-name) :directory directory))
        ((= code +error-wrong-thread+)
         (error 'webview-wrong-thread :operation operation :webview nil))
        (t
         (error 'webview-call-error
                :operation operation :code code
                :message (cdr (assoc code *code-messages*))))))

(defmacro with-directory-retry ((directory) &body body)
  "Run BODY. The restart USE-VALUE sets the variable DIRECTORY (NIL: the
installed runtime) and runs BODY again."
  `(loop
     (restart-case (return (progn ,@body))
       (use-value (value)
         :report "Use another runtime directory (NIL: the installed runtime)."
         :interactive (lambda () (read-value "Runtime directory, or NIL"))
         (setf ,directory value)))))

(defun call-with-directory (directory function)
  "Call FUNCTION with DIRECTORY as a foreign UTF-8 string, or NULL for NIL."
  (if directory
      (cffi:with-foreign-string (pointer (etypecase directory
                                           (string directory)
                                           (pathname (uiop:native-namestring directory)))
                                         :encoding :utf-8)
        (funcall function pointer))
      (funcall function (cffi:null-pointer))))

(defun runtime-version (&key (directory *runtime-directory*))
  "The version string of the web engine in DIRECTORY (NIL: the installed one).
Opens no window. Signals WEBVIEW-RUNTIME-MISSING with the restart USE-VALUE
(another directory, or NIL; the call is retried)."
  (ensure-natives)
  (with-directory-retry (directory)
    (cffi:with-foreign-object (buffer :char 128)
      (check-code :create
                  (call-with-directory
                   directory (lambda (pointer) (%runtime-version pointer buffer 128)))
                  :directory directory)
      (cffi:foreign-string-to-lisp buffer :encoding :utf-8))))

(defun check-runtime ()
  "(RUNTIME-VERSION) with the extra restart CONTINUE, which returns NIL. This
is the load-time step."
  (restart-case (runtime-version)
    (continue ()
      :report "Go on without the web engine."
      nil)))
