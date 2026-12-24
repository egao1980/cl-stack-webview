(in-package #:cl-stack-webview)

;;; Contract stubs: the public functions exist and signal. The implementation
;;; replaces this file. Signatures and behaviour: cl-stack
;;; docs/capabilities/cl-stack-webview.md.

(defun not-implemented (name)
  (error "cl-stack-webview contract stub: ~S is not implemented" name))

(defvar *runtime-directory* nil
  "NIL: the platform finds the installed web engine. A pathname: a directory
holding a fixed-version engine (Windows: a WebView2 fixed version folder).
Its initial value is the environment variable CL_STACK_WEBVIEW_RUNTIME.")

(defclass webview ()
  ()
  (:documentation "One native window with a web view. Made by MAKE-WEBVIEW."))

(defun platform ()
  (not-implemented 'platform))

(defun load-natives (&key directory)
  (declare (ignore directory))
  (not-implemented 'load-natives))

(defun native-library-path ()
  (not-implemented 'native-library-path))

(defun bound-foreign-functions ()
  (not-implemented 'bound-foreign-functions))

(defun library-version ()
  (not-implemented 'library-version))

(defun runtime-name ()
  (not-implemented 'runtime-name))

(defun runtime-version (&key (directory *runtime-directory*))
  (declare (ignore directory))
  (not-implemented 'runtime-version))

(defun check-runtime ()
  (not-implemented 'check-runtime))

(defun webview-features ()
  (not-implemented 'webview-features))

(defun helper-executable ()
  (not-implemented 'helper-executable))

(defun helper-command (url &key title width height token-field token-stdin debug)
  (declare (ignore url title width height token-field token-stdin debug))
  (not-implemented 'helper-command))

(defun make-webview (&key url title (width 640) (height 480) debug)
  (declare (ignore url title width height debug))
  (not-implemented 'make-webview))

(defun webview-alive-p (webview)
  (declare (ignore webview))
  (not-implemented 'webview-alive-p))

(defun webview-ui-thread-p (webview)
  (declare (ignore webview))
  (not-implemented 'webview-ui-thread-p))

(defun webview-run (webview)
  (declare (ignore webview))
  (not-implemented 'webview-run))

(defun webview-terminate (webview)
  (declare (ignore webview))
  (not-implemented 'webview-terminate))

(defun webview-dispatch (webview thunk)
  (declare (ignore webview thunk))
  (not-implemented 'webview-dispatch))

(defun webview-set-title (webview title)
  (declare (ignore webview title))
  (not-implemented 'webview-set-title))

(defun webview-set-size (webview width height &key (hint :none))
  (declare (ignore webview width height hint))
  (not-implemented 'webview-set-size))

(defun webview-navigate (webview url)
  (declare (ignore webview url))
  (not-implemented 'webview-navigate))

(defun webview-capture (webview &key (timeout 10))
  (declare (ignore webview timeout))
  (not-implemented 'webview-capture))

(defun webview-destroy (webview)
  (declare (ignore webview))
  (not-implemented 'webview-destroy))

(defmacro with-webview ((var &rest make-webview-args) &body body)
  "Bind VAR to (MAKE-WEBVIEW . MAKE-WEBVIEW-ARGS), run BODY, destroy the webview on any exit."
  `(let ((,var (make-webview ,@make-webview-args)))
     (unwind-protect (progn ,@body)
       (webview-destroy ,var))))
