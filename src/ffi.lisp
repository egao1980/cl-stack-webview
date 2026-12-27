(in-package #:cl-stack-webview)

;;; The whole foreign interface: the fifteen clsw_ functions of
;;; c/cl_stack_webview.h and nothing else. One table makes the bindings and
;;; the list BOUND-FOREIGN-FUNCTIONS returns, so the two cannot drift. No
;;; webview_ function is bound; none of these is variadic.

(cffi:defctype utf8 (:string :encoding :utf-8)
  "A NUL-terminated UTF-8 string (rule 9).")

(defmacro define-natives (&body specs)
  "SPECS are (c-name lisp-name return-type . arguments), as for CFFI:DEFCFUN."
  `(progn
     ,@(loop for (c-name lisp-name return-type . arguments) in specs
             collect `(cffi:defcfun (,c-name ,lisp-name) ,return-type ,@arguments))
     (defparameter *bound-foreign-functions* ',(mapcar #'first specs)
       "The C names this binding binds, in the order of the header.")))

(define-natives
  ("clsw_abi_version" %abi-version :int)
  ("clsw_library_version" %library-version utf8)
  ("clsw_runtime_name" %runtime-name utf8)
  ("clsw_features" %features :int)
  ("clsw_runtime_version" %runtime-version :int
   (runtime-directory :pointer) (buffer :pointer) (size :size))
  ("clsw_create" %create :int
   (debug :int) (runtime-directory :pointer) (out :pointer))
  ("clsw_destroy" %destroy :int (webview :pointer))
  ("clsw_run" %run :int (webview :pointer))
  ("clsw_terminate" %terminate :int (webview :pointer))
  ("clsw_dispatch" %dispatch :int
   (webview :pointer) (function :pointer) (argument :pointer))
  ("clsw_set_title" %set-title :int (webview :pointer) (title utf8))
  ("clsw_set_size" %set-size :int
   (webview :pointer) (width :int) (height :int) (hint :int))
  ("clsw_navigate" %navigate :int (webview :pointer) (url utf8))
  ("clsw_capture_png" %capture-png :int
   (webview :pointer) (timeout-ms :int) (data :pointer) (size :pointer))
  ("clsw_free" %free :void (data :pointer)))

;;; Constants of the header.

(defconstant +abi-version+ 1 "CLSW_ABI_VERSION this binding was written for.")
(defconstant +error-invalid-state+ -3)
(defconstant +error-missing-runtime+ -5)

(defconstant +error-wrong-thread+ -102)
(defconstant +feature-capture+ 1)

(defparameter *code-messages*
  '((-1 . "unspecified error")
    (-2 . "invalid argument")
    (-3 . "invalid state")
    (-4 . "canceled: the loop was terminated")
    (-5 . "the web engine is missing")
    (-100 . "not supported by this build of the library")
    (-101 . "timed out"))
  "CLSW_ERROR_ code to a message for WEBVIEW-CALL-ERROR.")

(defparameter *size-hints*
  '((:none . 0) (:min . 1) (:max . 2) (:fixed . 3))
  "WEBVIEW-SET-SIZE's HINT to CLSW_HINT_.")

(defmacro with-toolkit-traps (&body body)
  "Run BODY with the float traps masked that native toolkits trip (rule 5)."
  `(float-features:with-float-traps-masked (:invalid :divide-by-zero :overflow :inexact)
     ,@body))
