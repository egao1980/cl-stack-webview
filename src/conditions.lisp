(in-package #:cl-stack-webview)

;;; The condition types are part of the contract (cl-stack
;;; docs/capabilities/cl-stack-webview.md, "Conditions and restarts").

(define-condition webview-error (error)
  ()
  (:documentation "Root of every error this binding signals."))

(define-condition webview-library-missing (webview-error)
  ((platform :initarg :platform :reader webview-error-platform)
   (library :initarg :library :reader webview-error-library)
   (searched :initarg :searched :initform nil :reader webview-error-searched))
  (:report (lambda (c s)
             (format s "cl-stack-webview: the native file ~A for ~A was not found.~@[ Searched: ~{~A~^, ~}.~]"
                     (webview-error-library c) (webview-error-platform c)
                     (webview-error-searched c))))
  (:documentation "The native library or the helper executable is not in the overlay.
PLATFORM is the os-arch pair, LIBRARY the file name, SEARCHED the paths tried."))

(define-condition webview-runtime-missing (webview-error)
  ((platform :initarg :platform :reader webview-error-platform)
   (runtime :initarg :runtime :reader webview-error-runtime)
   (directory :initarg :directory :initform nil :reader webview-error-directory))
  (:report (lambda (c s)
             (format s "cl-stack-webview: ~A is missing on ~A~@[ (looked in ~A)~]."
                     (webview-error-runtime c) (webview-error-platform c)
                     (webview-error-directory c))))
  (:documentation "The system web engine the library needs is not installed.
RUNTIME names it, DIRECTORY is the *RUNTIME-DIRECTORY* in effect or NIL."))

(define-condition webview-call-error (webview-error)
  ((operation :initarg :operation :reader webview-error-operation)
   (code :initarg :code :reader webview-error-code)
   (message :initarg :message :initform nil :reader webview-error-message))
  (:report (lambda (c s)
             (format s "cl-stack-webview: ~(~A~) failed with code ~D~@[: ~A~]."
                     (webview-error-operation c) (webview-error-code c)
                     (webview-error-message c))))
  (:documentation "A native call returned an error code."))

(define-condition webview-wrong-thread (webview-error)
  ((operation :initarg :operation :reader webview-error-operation)
   (webview :initarg :webview :initform nil :reader webview-error-webview))
  (:report (lambda (c s)
             (if (webview-error-webview c)
                 (format s "cl-stack-webview: ~(~A~) must be called on the UI thread of ~A; use WEBVIEW-DISPATCH."
                         (webview-error-operation c) (webview-error-webview c))
                 (format s "cl-stack-webview: ~(~A~): the web engine belongs to the thread that made the first webview, for the life of the process. Make every webview on that thread."
                         (webview-error-operation c)))))
  (:documentation "A UI-thread-only operation was called on another thread.
Operation :CREATE and webview NIL (Linux): MAKE-WEBVIEW was called on another
thread than the first one; GTK and WebKit were not called."))

(define-condition webview-destroyed (webview-error)
  ((operation :initarg :operation :reader webview-error-operation)
   (webview :initarg :webview :reader webview-error-webview))
  (:report (lambda (c s)
             (format s "cl-stack-webview: ~(~A~) on the destroyed ~A."
                     (webview-error-operation c) (webview-error-webview c))))
  (:documentation "An operation on a webview after WEBVIEW-DESTROY."))

(define-condition webview-unsupported (webview-error)
  ((operation :initarg :operation :reader webview-error-operation)
   (platform :initarg :platform :reader webview-error-platform))
  (:report (lambda (c s)
             (format s "cl-stack-webview: ~(~A~) is not supported on ~A."
                     (webview-error-operation c) (webview-error-platform c))))
  (:documentation "The platform's native library lacks this operation (see WEBVIEW-FEATURES)."))
