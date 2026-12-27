(in-package #:cl-stack-webview/tests)

;;; WebKitGTK: the thread that owns it, sizes, capture. The first three tests
;;; open no window. The rest are opt-in (CL_STACK_WEBVIEW_WINDOW_TESTS) and,
;;; as the toolkit asks, make every window on the thread that runs the tests.

(defmacro on-linux (&body body)
  `(if (uiop:os-unix-p)
       (if (uiop:os-macosx-p)
           (skip "Linux only")
           (progn ,@body))
       (skip "Linux only")))

(deftest linux-has-capture
  (on-linux
    (ok (member :capture (webview-features)))))

(deftest wrong-thread-without-a-webview
  (let ((text (princ-to-string
               (make-condition 'webview-wrong-thread :operation :create :webview nil))))
    (ok (search "create" text))
    (ok (search "thread" text))
    (ng (search "NIL" text) "no webview exists yet, so none is named")
    (ng (search "WEBVIEW-DISPATCH" text) "there is nothing to dispatch to")))

(defun no-display-p ()
  "True when GDK is told to use X11 and no X display is named, so that nothing
can open a window. Without GDK_BACKEND=x11 it would look for a Wayland one."
  (flet ((variable (name)
           (let ((value (uiop:getenv name)))
             (and value (plusp (length value)) value))))
    (and (equal (variable "GDK_BACKEND") "x11")
         (null (variable "DISPLAY"))
         (null (variable "WAYLAND_DISPLAY")))))

(deftest no-display-claims-no-thread
  (on-linux
    (if (not (no-display-p))
        (skip "runs with GDK_BACKEND=x11 and neither DISPLAY nor WAYLAND_DISPLAY")
        (flet ((attempt ()
                 (handler-case (progn (webview-destroy (make-webview)) :made)
                   (webview-error (c) (type-of c)))))
          (let ((elsewhere nil))
            (ok (eq (attempt) 'webview-call-error))
            (ok (null (bt:join-thread (spawn (lambda () (setf elsewhere (attempt)))))))
            (ok (eq elsewhere 'webview-call-error)
                "a failure before the engine leaves the next thread free to try"))))))

;;; Windows

(defun make-elsewhere ()
  "What MAKE-WEBVIEW does on a new thread: a condition, or :MADE."
  (let ((result nil))
    (bt:join-thread
     (spawn (lambda ()
              (setf result
                    (handler-case (progn (webview-destroy (make-webview)) :made)
                      (webview-error (c) c))))))
    result))

(deftest windows-belong-to-the-first-thread
  (when-windows-allowed
    (on-linux
      (flet ((refused-p (condition)
               (and (typep condition 'webview-wrong-thread)
                    (eq (webview-error-operation condition) :create)
                    (null (webview-error-webview condition)))))
        (with-test-webview (w :url *page* :title "cl-stack-webview first" :width 300 :height 200)
          (ok (refused-p (make-elsewhere)) "while a webview is alive")
          (ok (webview-alive-p w))
          (ok (png-p (webview-capture w))))
        (ok (refused-p (make-elsewhere)) "after it was destroyed")
        (testing "one window after the other on the same thread"
          (loop repeat 2
                do (with-test-webview (w :url *other-page* :title "cl-stack-webview next"
                                         :width 320 :height 240)
                     (let ((worker (spawn (lambda () (sleep 0.3) (webview-terminate w)))))
                       (ok (eq (webview-run w) t))
                       (ok (null (bt:join-thread worker))))
                     (ok (png-p (webview-capture w))))))))))

(deftest-parametrize size-hint-is-accepted
    ((hint) :ids ("none" "min" "max" "fixed")
     (:none)
     (:min)
     (:max)
     (:fixed))
  (when-windows-allowed
    (with-test-webview (w :title "cl-stack-webview hints" :width 300 :height 200)
      (ok (eq (webview-set-size w 360 260 :hint hint) t)))))

(defun colour-page (colour)
  (format nil "data:text/html,<body style='margin:0;background:~A'></body>" colour))

(deftest capture-shows-the-page
  (when-windows-allowed
    (on-linux
      (with-test-webview (w :url (colour-page "red") :title "cl-stack-webview colours"
                            :width 300 :height 200)
        (let ((red (webview-capture w)))
          (ok (png-p red))
          (ok (= (png-width red) 300))
          (ok (= (png-height red) 200))
          (ok (equalp red (webview-capture w)) "the same page gives the same picture")
          (testing "a new size and a new page are in the next capture"
            (webview-set-size w 340 220)
            (webview-navigate w (colour-page "blue"))
            (let ((blue (webview-capture w)))
              (ok (= (png-width blue) 340))
              (ok (= (png-height blue) 220)))
            (let ((worker (spawn (lambda () (sleep 1) (webview-terminate w)))))
              (webview-run w)
              (bt:join-thread worker))
            (webview-set-size w 300 200)
            (let ((blue (webview-capture w)))
              (ok (= (png-width blue) 300))
              (ng (equalp red blue)))))))))

(defun capture-outcome (webview timeout)
  "Values: :captured or the error code, and the seconds it took."
  (let* ((start (get-internal-real-time))
         (outcome (handler-case (progn (webview-capture webview :timeout timeout) :captured)
                    (webview-call-error (c) (webview-error-code c)))))
    (values outcome
            (/ (- (get-internal-real-time) start) internal-time-units-per-second))))

(deftest capture-time-limit
  (when-windows-allowed
    (on-linux
      (testing "a server that never answers: there is no first page"
        (let ((listener (usocket:socket-listen "127.0.0.1" 0 :reuse-address t)))
          (unwind-protect
               (with-test-webview (w :url (format nil "http://127.0.0.1:~D/"
                                                  (usocket:get-local-port listener))
                                     :title "cl-stack-webview silent" :width 300 :height 200)
                 (multiple-value-bind (outcome seconds) (capture-outcome w 1)
                   (ok (eql outcome -101))
                   (ok (<= 9/10 seconds 3))))
            (usocket:socket-close listener))))
      (testing "a script that does not return for four seconds"
        (with-test-webview
            (w :url (format nil "data:text/html,<script>~A</script>"
                            "var e=Date.now()+4000;while(Date.now()<e){}")
               :title "cl-stack-webview busy" :width 300 :height 200)
          (multiple-value-bind (outcome seconds) (capture-outcome w 1)
            (ok (eql outcome -101))
            (ok (<= 9/10 seconds 3)))
          (ok (eq (capture-outcome w 20) :captured) "the webview is usable afterwards"))))))
