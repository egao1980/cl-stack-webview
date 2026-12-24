(in-package #:cl-stack-webview/tests)

;;; Real-window tests. Opt-in (CL_STACK_WEBVIEW_WINDOW_TESTS); every window
;;; is destroyed by the test that made it, also when the test fails. A
;;; watchdog thread terminates a loop that would otherwise never end.

(defmacro with-test-webview ((var &rest make-webview-args) &body body)
  "Make a webview, run BODY under a watchdog, destroy the webview on any exit."
  `(let ((,var (make-webview ,@make-webview-args)))
     (unwind-protect (with-watchdog (,var) ,@body)
       (webview-destroy ,var))))

(defmacro guarded ((board) &body body)
  "BODY for a dispatched thunk: an error is noted under :thunk-error, not signalled."
  `(handler-case (progn ,@body)
     (error (condition) (note ,board :thunk-error condition))))

(deftest window-smoke
  (when-windows-allowed
    (let ((board (make-board))
          (main (bt:current-thread))
          (png nil)
          (run-result nil)
          (webview nil))
      (with-test-webview (w :url *page* :title "cl-stack-webview test" :width 400 :height 300)
        (setf webview w)
        (ok (typep w 'webview))
        (ok (webview-alive-p w))
        (ok (webview-ui-thread-p w) "the creating thread is the UI thread")
        (let ((worker
                (spawn (lambda ()
                         (sleep 0.5)
                         (note board :worker-ui-p (webview-ui-thread-p w))
                         (note board :dispatch
                               (webview-dispatch
                                w (lambda ()
                                    (guarded (board)
                                      (note board :thunk-thread (bt:current-thread))
                                      (note board :thunk-ui-p (webview-ui-thread-p w))
                                      (note board :set-title (webview-set-title w "a new title"))
                                      (note board :set-size (webview-set-size w 500 350))
                                      (note board :navigate (webview-navigate w *other-page*))
                                      (setf png (webview-capture w)))
                                    (note board :terminate (webview-terminate w)))))))))
          (setf run-result (webview-run w))
          (ok (null (bt:join-thread worker)) "the worker thread saw no error"))
        (ok (eq run-result t) "webview-run returns T once terminated")
        (ok (not (noted-p board :thunk-error)) "the dispatched thunk saw no error")
        (testing "dispatch from another thread runs the thunk on the UI thread"
          (ok (eq (noted board :dispatch) t))
          (ok (noted-p board :worker-ui-p))
          (ok (null (noted board :worker-ui-p)))
          (ok (eq (noted board :thunk-thread) main))
          (ok (eq (noted board :thunk-ui-p) t)))
        (testing "title, size and navigation return T"
          (ok (eq (noted board :set-title) t))
          (ok (eq (noted board :set-size) t))
          (ok (eq (noted board :navigate) t))
          (ok (eq (noted board :terminate) t)))
        (testing "capture returns the page as PNG octets"
          (ok (typep png '(simple-array (unsigned-byte 8) (*))))
          (ok (png-p png))
          (when (png-p png)
            ;; 500 x 350 logical pixels at a display scale between 1 and 4
            (ok (<= 500 (png-width png) 2000))
            (ok (<= 350 (png-height png) 1400))))
        (ok (webview-alive-p w) "a terminated webview is alive until it is destroyed"))
      (testing "after destroy"
        (ng (webview-alive-p webview))
        (ok (null (webview-destroy webview)) "destroy is idempotent")
        (ok (null (webview-terminate webview)) "terminate is a no-op")
        (ok (signals (webview-run webview) 'webview-destroyed))
        (ok (signals (webview-dispatch webview (lambda ())) 'webview-destroyed))
        (ok (signals (webview-set-title webview "x") 'webview-destroyed))
        (ok (signals (webview-set-size webview 300 200) 'webview-destroyed))
        (ok (signals (webview-capture webview) 'webview-destroyed))
        (let ((condition (handler-case (webview-navigate webview *page*)
                           (webview-destroyed (c) c))))
          (ok (typep condition 'webview-destroyed))
          (when (typep condition 'webview-destroyed)
            (ok (eq (webview-error-webview condition) webview))
            (ok (eq (webview-error-operation condition) :navigate))))))))

(deftest dispatch-from-several-threads-keeps-per-thread-order
  (when-windows-allowed
    (let ((board (make-board))
          (main (bt:current-thread))
          (threads 3)
          (count 40))
      (with-test-webview (w :title "cl-stack-webview dispatch test" :width 300 :height 200)
        (let* ((workers
                 (loop for worker below threads
                       collect (let ((worker worker))
                                 (spawn (lambda ()
                                          (dotimes (i count)
                                            (let ((i i))
                                              (webview-dispatch
                                               w (lambda ()
                                                   (note board worker
                                                         (cons i (eq (bt:current-thread) main))))))))))))
               (closer
                 (spawn (lambda ()
                          (note board :worker-errors
                                (remove nil (mapcar #'bt:join-thread workers)))
                          (webview-dispatch w (lambda () (webview-terminate w)))))))
          (webview-run w)
          (ok (null (bt:join-thread closer)))
          (ok (null (noted board :worker-errors))))
        (dotimes (worker threads)
          (let ((seen (mapcar #'cdr (remove worker (notes board) :key #'car :test-not #'eql))))
            (testing (format nil "thread ~D" worker)
              (ok (equal (mapcar #'car seen) (loop for i below count collect i))
                  "every thunk ran once, in the order it was dispatched")
              (ok (every #'cdr seen) "on the UI thread"))))))))

(deftest capture-runs-no-dispatched-thunk
  (when-windows-allowed
    (if (not (member :capture (webview-features)))
        (skip "this platform's library has no capture")
        (let ((board (make-board)))
          (with-test-webview (w :url *page* :title "cl-stack-webview capture test" :width 320 :height 240)
            (let ((worker
                    (spawn (lambda ()
                             (sleep 0.5)
                             ;; One thunk queues the three below, so all of them
                             ;; are queued before the capture starts.
                             (webview-dispatch
                              w (lambda ()
                                  (webview-dispatch
                                   w (lambda ()
                                       (guarded (board)
                                         (note board :capture-start)
                                         (note board :png (png-p (webview-capture w)))
                                         (note board :capture-end))))
                                  (webview-dispatch w (lambda () (note board :second)))
                                  (webview-dispatch w (lambda () (webview-terminate w)))))))))
              (webview-run w)
              (ok (null (bt:join-thread worker))))
            (ok (not (noted-p board :thunk-error)))
            (ok (eq (noted board :png) t))
            (ok (equal (mapcar #'car (notes board))
                       '(:capture-start :png :capture-end :second))
                "a thunk dispatched before a capture ends runs after it"))))))

(define-condition thunk-failure (error) ())

(deftest thunk-errors-and-float-traps
  (when-windows-allowed
    (let ((board (make-board))
          (run-result nil))
      (with-test-webview (w :title "cl-stack-webview thunk test" :width 300 :height 200)
        (let ((worker
                (spawn (lambda ()
                         (sleep 0.3)
                         (webview-dispatch w (lambda ()
                                               (note board :before)
                                               (error 'thunk-failure)
                                               (note board :not-reached)))
                         (webview-dispatch w (lambda ()
                                               (note board :quotient
                                                     (handler-case (divide *one* *zero*)
                                                       (arithmetic-error () :trapped)))))
                         (webview-dispatch w (lambda () (webview-terminate w)))))))
          (handler-bind ((thunk-failure
                           (lambda (condition)
                             (declare (ignore condition))
                             (note board :continue-offered (and (find-restart 'continue) t))
                             (continue))))
            (setf run-result (webview-run w)))
          (ok (null (bt:join-thread worker))))
        (testing "a handler around webview-run sees a thunk's error and can skip the thunk"
          (ok (noted-p board :before))
          (ok (eq (noted board :continue-offered) t))
          (ok (not (noted-p board :not-reached)))
          (ok (eq run-result t) "the loop went on to the next thunks"))
        (testing "thunks run with float traps masked"
          (let ((quotient (noted board :quotient)))
            (ok (floatp quotient))
            (ok (and (floatp quotient) (> quotient most-positive-single-float)))))))))

(deftest ui-thread-only-operations
  (when-windows-allowed
    (with-test-webview (w :title "cl-stack-webview thread test" :width 300 :height 200)
      (let* ((operations
               (list (cons :set-title (lambda () (webview-set-title w "x")))
                     (cons :set-size (lambda () (webview-set-size w 320 240)))
                     (cons :navigate (lambda () (webview-navigate w *page*)))
                     (cons :capture (lambda () (webview-capture w :timeout 2)))
                     (cons :destroy (lambda () (webview-destroy w)))))
             (results nil)
             (worker
               (spawn (lambda ()
                        (setf results
                              (loop for (name . function) in operations
                                    collect (handler-case (progn (funcall function) (list name :returned))
                                              (webview-wrong-thread (c)
                                                (list name
                                                      (webview-error-operation c)
                                                      (eq (webview-error-webview c) w))))))))))
        (ok (null (bt:join-thread worker)))
        (loop for (name) in operations
              do (ok (equal (assoc name results) (list name name t))
                     (format nil "~(~A~) off the UI thread signals webview-wrong-thread" name)))
        (ok (webview-alive-p w))))))

(deftest missing-runtime-opens-no-window
  (on-windows-os ("elsewhere the web engine is a link-time dependency of the library")
    (when-windows-allowed
      (with-fixture (directory empty-directory)
        (let ((*runtime-directory* directory))
          (testing "make-webview signals webview-runtime-missing"
            (let ((result (handler-case (make-webview :title "must not open")
                            (webview-runtime-missing (c) c))))
              (unless (typep result 'webview-runtime-missing)
                (webview-destroy result))
              (ok (typep result 'webview-runtime-missing))
              (when (typep result 'webview-runtime-missing)
                (ok (equal (webview-error-directory result) directory))
                (ok (equal (webview-error-platform result) (platform))))))
          (testing "use-value retries with another directory; NIL is the installed runtime"
            (let ((w (handler-bind ((webview-runtime-missing
                                      (lambda (c) (use-value nil c))))
                       (make-webview :title "cl-stack-webview restart test" :width 300 :height 200))))
              (unwind-protect (ok (webview-alive-p w))
                (webview-destroy w)))))))))
