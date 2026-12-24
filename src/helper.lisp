(in-package #:cl-stack-webview)

;;; The helper executable: a window in its own process. This file only finds
;;; it and builds its command line; the backend launches it.

(defun helper-file-name ()
  (if (uiop:os-windows-p)
      "cl-stack-webview-helper.exe"
      "cl-stack-webview-helper"))

(defun helper-executable ()
  "The absolute pathname of the helper executable, beside the library.
Signals WEBVIEW-LIBRARY-MISSING, with no restart, when it is not there."
  (let* ((name (helper-file-name))
         (directories
           (if *native-library-path*
               (list (uiop:pathname-directory-pathname *native-library-path*))
               (asdf-native:search-directories (native-component))))
         (candidates (loop for directory in directories
                           collect (merge-pathnames name directory))))
    (or (find-if #'uiop:file-exists-p candidates)
        (error 'webview-library-missing
               :platform (platform) :library name :searched candidates))))

(defun helper-command (url &key title width height token-field token-stdin debug)
  "The argument list to launch the helper on URL, program first, options in
the helper's order, absent ones left out. There is no token argument: the
token goes in the helper's environment (CL_STACK_WEBVIEW_TOKEN) or, with
TOKEN-STDIN, on the first line of its standard input."
  (check-type url string)
  (check-type title (or null string))
  (check-type width (or null (integer 1)))
  (check-type height (or null (integer 1)))
  (check-type token-field (or null string))
  (append (list (uiop:native-namestring (helper-executable)) "--url" url)
          (and title (list "--title" title))
          (and width (list "--width" (format nil "~D" width)))
          (and height (list "--height" (format nil "~D" height)))
          (and token-field (list "--token-field" token-field))
          (and token-stdin (list "--token-stdin"))
          (and debug (list "--debug"))))
