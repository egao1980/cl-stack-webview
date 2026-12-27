(in-package #:cl-stack-webview)

;;; Windows. The native library owns the queue of dispatched functions, their
;;; order, the hold-back during a capture and the termination state
;;; (c/cl_stack_webview.cc). This file keeps, per webview, the pointer under a
;;; lock and, globally, the table from the integer a dispatched function
;;; carries to its thunk: no pointer to a Lisp object crosses the FFI.

(defclass webview ()
  ((pointer :initarg :pointer :initform nil :accessor webview-pointer
            :documentation "The clsw_webview, NIL once destroyed. Guarded by LOCK.")
   (lock :initform (bt:make-lock "cl-stack-webview") :reader webview-lock
         :documentation "Held across clsw_dispatch and clsw_terminate, which only
queue and post; never across the loop, a capture, destroy or a thunk.")
   (thread :initform (bt:current-thread) :reader webview-thread
           :documentation "The UI thread: the one that called MAKE-WEBVIEW.")
   (depth :initform 0 :accessor webview-depth
          :documentation "UI thread only: WEBVIEW-RUN and WEBVIEW-CAPTURE calls on the stack."))
  (:documentation "One native window with a web view. Made by MAKE-WEBVIEW."))

(defun webview-alive-p (webview)
  "True until WEBVIEW-DESTROY. Any thread."
  (check-type webview webview)
  (and (webview-pointer webview) t))

(defun webview-ui-thread-p (webview)
  "True on the thread that made WEBVIEW. Any thread."
  (check-type webview webview)
  (eq (bt:current-thread) (webview-thread webview)))

(defun usable-pointer (webview operation)
  "WEBVIEW's pointer for a UI-thread-only OPERATION. Destroyed is checked
before the thread (rule 7 names every operation)."
  (check-type webview webview)
  (let ((pointer (webview-pointer webview)))
    (unless pointer
      (error 'webview-destroyed :operation operation :webview webview))
    (unless (webview-ui-thread-p webview)
      (error 'webview-wrong-thread :operation operation :webview webview))
    pointer))

;;; Dispatched thunks

(defvar *thunks* (make-hash-table)
  "Integer to (webview . thunk): thunks dispatched and not yet run.")
(defvar *thunks-lock* (bt:make-lock "cl-stack-webview thunks"))
(defvar *thunk-counter* 0)

(defun register-thunk (webview thunk)
  (bt:with-lock-held (*thunks-lock*)
    (let ((id (incf *thunk-counter*)))
      (setf (gethash id *thunks*) (cons webview thunk))
      id)))

(defun take-thunk (id)
  "Remove and return the thunk registered under ID, or NIL."
  (bt:with-lock-held (*thunks-lock*)
    (let ((entry (gethash id *thunks*)))
      (remhash id *thunks*)
      (cdr entry))))

(defun forget-thunks (webview)
  "Drop the thunks of WEBVIEW that never ran (rule 2: dropped at destroy)."
  (bt:with-lock-held (*thunks-lock*)
    (let ((ids (loop for id being the hash-keys of *thunks* using (hash-value entry)
                     when (eq (car entry) webview) collect id)))
      (dolist (id ids)
        (remhash id *thunks*)))))

(cffi:defcallback run-thunk :void ((argument :pointer))
  ;; Called by the library on the UI thread, inside WEBVIEW-RUN and never
  ;; inside a capture. CONTINUE unwinds Lisp frames only, back to here; this
  ;; function then returns normally into the C++ frames (rule 4).
  (let ((thunk (take-thunk (cffi:pointer-address argument))))
    (when thunk
      (with-simple-restart (continue "Return from the dispatched thunk.")
        (with-toolkit-traps (funcall thunk))))))

;;; The API

(defun make-webview (&key url title (width 640) (height 480) debug)
  "Create a window with a web view; the calling thread becomes its UI thread.
Sets TITLE and the size (logical pixels) and starts loading URL when given.
DEBUG enables the engine's developer tools. Signals WEBVIEW-RUNTIME-MISSING,
without opening a window, when the engine is missing; the restart USE-VALUE
takes another runtime directory (NIL: the installed runtime) and retries.
On Linux every webview of a process is made on the thread that made the first
one; elsewhere this signals WEBVIEW-WRONG-THREAD (webview NIL), no window."
  (check-type url (or null string))
  (check-type title (or null string))
  (check-type width (integer 1))
  (check-type height (integer 1))
  (ensure-natives)
  (let ((directory *runtime-directory*))
    (with-directory-retry (directory)
      (let ((webview
              (cffi:with-foreign-object (out :pointer)
                (check-code :create
                            (with-toolkit-traps
                              (call-with-directory
                               directory
                               (lambda (pointer) (%create (if debug 1 0) pointer out))))
                            :directory directory)
                (make-instance 'webview :pointer (cffi:mem-ref out :pointer))))
            (complete nil))
        (unwind-protect
             (progn
               (when title (webview-set-title webview title))
               (webview-set-size webview width height)
               (when url (webview-navigate webview url))
               (setf complete t)
               webview)
          (unless complete
            (webview-destroy webview)))))))

(defun webview-run (webview)
  "Run the toolkit loop until WEBVIEW-TERMINATE or until the user closes the
window. UI thread. Dispatched thunks run in its dynamic extent. Returns T."
  (let ((pointer (usable-pointer webview :run)))
    (incf (webview-depth webview))
    (unwind-protect (check-code :run (with-toolkit-traps (%run pointer)))
      (decf (webview-depth webview)))))

(defun webview-terminate (webview)
  "Make WEBVIEW-RUN return; before WEBVIEW-RUN, make the next one return at
once. Any thread. T, or NIL when WEBVIEW is destroyed."
  (check-type webview webview)
  (let ((code (bt:with-lock-held ((webview-lock webview))
                (let ((pointer (webview-pointer webview)))
                  (and pointer (%terminate pointer))))))
    (and code (check-code :terminate code))))

(defun webview-dispatch (webview thunk)
  "Queue THUNK, a function of no arguments, for the UI thread. Any thread.
Thunks from one thread run in the order they were dispatched, each once,
inside WEBVIEW-RUN, never inside WEBVIEW-CAPTURE, each inside a CONTINUE
restart and with float traps masked. Returns T."
  (check-type webview webview)
  (check-type thunk function)
  (let ((code
          (bt:with-lock-held ((webview-lock webview))
            (let ((pointer (webview-pointer webview)))
              (unless pointer
                (error 'webview-destroyed :operation :dispatch :webview webview))
              (let* ((id (register-thunk webview thunk))
                     (code (%dispatch pointer (cffi:callback run-thunk)
                                      (cffi:make-pointer id))))
                (unless (zerop code)
                  (take-thunk id))
                code)))))
    (check-code :dispatch code)))

(defun webview-set-title (webview title)
  "Set the window title. UI thread. Returns T."
  (check-type title string)
  (check-code :set-title (%set-title (usable-pointer webview :set-title) title)))

(defun webview-set-size (webview width height &key (hint :none))
  "Set the window size in logical pixels. HINT is :NONE, :MIN, :MAX or :FIXED.
UI thread. Returns T."
  (check-type width (integer 1))
  (check-type height (integer 1))
  (check-type hint (member :none :min :max :fixed))
  (check-code :set-size
              (with-toolkit-traps
                (%set-size (usable-pointer webview :set-size) width height
                           (cdr (assoc hint *size-hints*))))))

(defun webview-navigate (webview url)
  "Start loading URL; does not wait for the page. UI thread. Returns T."
  (check-type url string)
  (check-code :navigate (%navigate (usable-pointer webview :navigate) url)))

(defun webview-capture (webview &key (timeout 10))
  "The page as PNG octets, a (SIMPLE-ARRAY (UNSIGNED-BYTE 8) (*)). UI thread.
Blocks, running the toolkit loop, for at most TIMEOUT seconds; no dispatched
thunk runs meanwhile. Signals WEBVIEW-CALL-ERROR on a timeout or when the loop
was terminated meanwhile, WEBVIEW-UNSUPPORTED where :CAPTURE is not a feature."
  (check-type timeout (real 0))
  (let ((pointer (usable-pointer webview :capture)))
    (unless (member :capture (webview-features))
      (error 'webview-unsupported :operation :capture :platform (platform)))
    (cffi:with-foreign-objects ((data :pointer) (size :size))
      (setf (cffi:mem-ref data :pointer) (cffi:null-pointer)
            (cffi:mem-ref size :size) 0)
      (incf (webview-depth webview))
      (check-code :capture
                  (unwind-protect
                       (with-toolkit-traps
                         (%capture-png pointer
                                       (min (ceiling (* 1000 timeout)) (1- (expt 2 31)))
                                       data size))
                    (decf (webview-depth webview))))
      (let ((bytes (cffi:mem-ref data :pointer))
            (count (cffi:mem-ref size :size)))
        (unwind-protect
             (let ((octets (make-array count :element-type '(unsigned-byte 8))))
               (dotimes (i count octets)
                 (setf (aref octets i) (cffi:mem-aref bytes :uint8 i))))
          (%free bytes))))))

(defun webview-destroy (webview)
  "Close the window and free WEBVIEW; thunks not yet run are dropped. UI
thread. Idempotent: NIL on a destroyed webview, on any thread. Returns NIL."
  (check-type webview webview)
  (when (webview-alive-p webview)
    (usable-pointer webview :destroy)
    (when (plusp (webview-depth webview))
      (error 'webview-call-error
             :operation :destroy :code +error-invalid-state+
             :message "called inside webview-run or webview-capture"))
    (let ((pointer (bt:with-lock-held ((webview-lock webview))
                     (shiftf (webview-pointer webview) nil))))
      (when pointer
        (let ((code (with-toolkit-traps (%destroy pointer))))
          (unless (zerop code)
            ;; The library refused: the webview is still there.
            (bt:with-lock-held ((webview-lock webview))
              (setf (webview-pointer webview) pointer))
            (check-code :destroy code)))
        (forget-thunks webview))))
  nil)

(defmacro with-webview ((var &rest make-webview-args) &body body)
  "Bind VAR to (MAKE-WEBVIEW . MAKE-WEBVIEW-ARGS), run BODY, destroy the webview on any exit."
  `(let ((,var (make-webview ,@make-webview-args)))
     (unwind-protect (progn ,@body)
       (webview-destroy ,var))))
