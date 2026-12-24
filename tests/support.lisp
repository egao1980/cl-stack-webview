(in-package #:cl-stack-webview/tests)

;;; Tests that open a window are opt-in: they run only when this variable is
;;; set to something other than the empty string or 0.

(defparameter *window-tests-variable* "CL_STACK_WEBVIEW_WINDOW_TESTS")

(defun window-tests-p ()
  (let ((value (uiop:getenv *window-tests-variable*)))
    (and value (string/= value "") (string/= value "0"))))

(defmacro when-windows-allowed (&body body)
  `(if (window-tests-p)
       (progn ,@body)
       (skip "opens a window: set CL_STACK_WEBVIEW_WINDOW_TESTS=1 to run it")))

(defmacro on-windows-os ((reason) &body body)
  `(if (uiop:os-windows-p)
       (progn ,@body)
       (skip ,reason)))

(deffixture empty-directory ()
  "A fresh empty directory, deleted afterwards."
  (let ((directory (uiop:ensure-directory-pathname
                    (merge-pathnames
                     (format nil "cl-stack-webview-test-~36R/"
                             (random (expt 36 10) (make-random-state t)))
                     (uiop:temporary-directory)))))
    (ensure-directories-exist directory)
    (yield directory)
    (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))

(defun wait-until (predicate &key (timeout 15) (interval 0.05))
  "Call PREDICATE until it returns true or TIMEOUT seconds passed. Its value, or NIL."
  (loop with deadline = (+ (get-internal-real-time)
                           (* timeout internal-time-units-per-second))
        for value = (funcall predicate)
        when value return value
        when (> (get-internal-real-time) deadline) return nil
        do (sleep interval)))

(defun spawn (function)
  "Run FUNCTION on a new thread. BT:JOIN-THREAD gives NIL, or the error it signalled."
  (bt:make-thread (lambda ()
                    (handler-case (progn (funcall function) nil)
                      (error (condition) condition)))
                  :name "cl-stack-webview test worker"))

(defmacro with-watchdog ((webview &key (seconds 30)) &body body)
  "Run BODY; terminate WEBVIEW's loop from another thread if BODY takes longer than SECONDS."
  (let ((done (gensym "DONE")) (thread (gensym "THREAD")))
    `(let* ((,done nil)
            (,thread (spawn (lambda ()
                              (wait-until (lambda () ,done) :timeout ,seconds)
                              (unless ,done (webview-terminate ,webview))))))
       (unwind-protect (progn ,@body)
         (setf ,done t)
         (bt:join-thread ,thread)))))

;;; A note board shared by the test thread and its workers.

(defstruct (board (:constructor make-board ()))
  (lock (bt:make-lock "board"))
  (entries '()))

(defun note (board key &optional (value t))
  (bt:with-lock-held ((board-lock board))
    (push (cons key value) (board-entries board)))
  value)

(defun noted-p (board key)
  (bt:with-lock-held ((board-lock board))
    (and (assoc key (board-entries board)) t)))

(defun noted (board key)
  (bt:with-lock-held ((board-lock board))
    (cdr (assoc key (board-entries board)))))

(defun notes (board)
  "Every (key . value), oldest first."
  (bt:with-lock-held ((board-lock board))
    (reverse (board-entries board))))

;;; Float division the compiler cannot fold.

(defparameter *one* 1f0)
(defparameter *zero* 0f0)

(declaim (notinline divide))
(defun divide (a b)
  (/ a b))

;;; PNG

(defun png-p (octets)
  (and (typep octets '(vector (unsigned-byte 8)))
       (> (length octets) 24)
       (equalp (subseq octets 0 8) #(137 80 78 71 13 10 26 10))))

(defun big-endian-32 (octets start)
  (loop with value = 0
        for i from start below (+ start 4)
        do (setf value (+ (* value 256) (aref octets i)))
        finally (return value)))

(defun png-width (octets) (big-endian-32 octets 16))
(defun png-height (octets) (big-endian-32 octets 20))

(defun read-octets (pathname)
  (with-open-file (stream pathname :element-type '(unsigned-byte 8))
    (let ((octets (make-array (file-length stream) :element-type '(unsigned-byte 8))))
      (read-sequence octets stream)
      octets)))

;;; Pages

(defparameter *page*
  "data:text/html,<!doctype html><title>one</title><body style='background:red'><h1>cl-stack-webview</h1></body>")

(defparameter *other-page*
  "data:text/html,<!doctype html><title>two</title><body style='background:green'><h1>second page</h1></body>")

;;; The helper executable

(defun helper-program ()
  (uiop:native-namestring (helper-executable)))

(defun run-helper (arguments &key env)
  "Run the helper to its end with an empty standard input. Values: exit code, stdout, stderr."
  (multiple-value-bind (code out err)
      (stack-process:run (cons (helper-program) arguments)
                         :input "" :output :string :error-output :string
                         :env env :timeout 30)
    (values code out err)))

(defstruct (line-reader (:constructor %make-line-reader ()))
  (lock (bt:make-lock "line reader"))
  (lines '())
  thread)

(defun start-line-reader (stream)
  "Collect the lines of STREAM on a thread, so a test can wait for one with a timeout."
  (let ((reader (%make-line-reader)))
    (setf (line-reader-thread reader)
          (spawn (lambda ()
                   (loop for line = (read-line stream nil nil)
                         while line
                         do (bt:with-lock-held ((line-reader-lock reader))
                              (setf (line-reader-lines reader)
                                    (append (line-reader-lines reader)
                                            (list (string-right-trim '(#\Return) line)))))))))
    reader))

(defun next-line (reader &key (timeout 20))
  "The next line the helper wrote, or NIL after TIMEOUT seconds."
  (wait-until (lambda ()
                (bt:with-lock-held ((line-reader-lock reader))
                  (pop (line-reader-lines reader))))
              :timeout timeout))

(defun send-line (stream line)
  (write-line line stream)
  (finish-output stream))

(defun free-port ()
  (let ((socket (usocket:socket-listen "127.0.0.1" 0)))
    (unwind-protect (usocket:get-local-port socket)
      (usocket:socket-close socket))))

(defun call-with-page-server (function)
  "Serve one page on a loopback port. FUNCTION gets the port and a function
that returns the requests seen so far as (path . query-string), oldest first."
  (let* ((lock (bt:make-lock "page server"))
         (seen '())
         (port (free-port))
         (server (stack-http-server:serve
                  (lambda (env)
                    (bt:with-lock-held (lock)
                      (push (cons (getf env :path-info) (getf env :query-string)) seen))
                    (list 200 '(:content-type "text/html; charset=utf-8")
                          (list "<!doctype html><title>helper</title><body style='background:green'>cl-stack-webview helper test</body>")))
                  :host "127.0.0.1" :port port)))
    (unwind-protect
         (funcall function port (lambda () (bt:with-lock-held (lock) (reverse seen))))
      (stack-http-server:stop server))))

(defmacro with-page-server ((port requests) &body body)
  `(call-with-page-server (lambda (,port ,requests) ,@body)))

(defparameter *token* "0123456789abcdefghijklmnopqrstuvwxyzABCD_-"
  "A well-formed token-gate token: 42 characters of [A-Za-z0-9_-].")
