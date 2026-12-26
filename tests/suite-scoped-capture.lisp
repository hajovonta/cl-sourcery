(in-package #:cl-sourcery-tests)

(def-suite :scoped-capture :in :cl-sourcery
  :description "Capture state across dynamic bindings, WITH-SOURCE-CAPTURE,
and the *LAST-SOURCE-TEXT* fallback")

(in-suite :scoped-capture)

(defun write-temp-source (name text)
  "Write TEXT to a fresh temp file and return its pathname."
  (let ((path (merge-pathnames (format nil "sourcery-~A-~D.lisp" name (random 1000000))
                               (uiop:temporary-directory))))
    (with-open-file (out path :direction :output :if-exists :supersede)
      (write-string text out))
    path))

(defparameter *scoped-file-text*
  "(in-package #:cl-sourcery-tests)

;; a comment the verbatim text keeps
(defun scoped-capture-fn (x)
  ;; inside the body
  (* x 2))
")

(defparameter *scoped-fn-text*
  "(defun scoped-capture-fn (x)
  ;; inside the body
  (* x 2))")

(test text-matches-form-p-checks-head-and-name
  (is (cl-sourcery::text-matches-form-p "(defun foo (x) x)" '(defun foo (x) x)))
  (is (cl-sourcery::text-matches-form-p "( DEFUN  Pkg::FOO (x) x)" '(defun foo (x) x)))
  (is (cl-sourcery::text-matches-form-p "(defun (setf foo) (v x) v)" '(defun (setf foo) (v x) v)))
  (is (cl-sourcery::text-matches-form-p "(defstruct (pt (:constructor mk)) x)" '(defstruct (pt (:constructor mk)) x)))
  (is (cl-sourcery::text-matches-form-p "(defpackage #:my-pkg (:use #:cl))" '(defpackage #:my-pkg (:use #:cl))))
  (is (not (cl-sourcery::text-matches-form-p "(defun bar (x) x)" '(defun foo (x) x))))
  (is (not (cl-sourcery::text-matches-form-p "(defmacro foo (x) x)" '(defun foo (x) x))))
  (is (not (cl-sourcery::text-matches-form-p "(test some-test (is t))" '(defun foo (x) x))))
  (is (not (cl-sourcery::text-matches-form-p "foo" '(defun foo (x) x))))
  (is (not (cl-sourcery::text-matches-form-p "(defun foo (x) x)" '(defun)))))

(test stale-last-source-text-is-not-attached-to-another-definition
  "Regression: a definition expanded without capture (form not EQ to anything
   the capturing reader returned) used to get *LAST-SOURCE-TEXT* whatever it
   was, i.e. the text of an unrelated form."
  (cl-sourcery:clear-registry)
  (cl-sourcery:activate)
  (unwind-protect
       (let ((cl-sourcery::*last-source-text* "(test unrelated-test (is (= 1 1)))"))
         (eval (list 'defun 'stale-fallback-fn '() 1))
         (let ((entry (cl-sourcery:get-source 'stale-fallback-fn)))
           (is (not (null entry)) "still registered")
           (is (null (cl-sourcery:source-entry-text entry)) "but without someone else's text")))
    (cl-sourcery:deactivate)
    (fmakunbound 'stale-fallback-fn)))

(test matching-last-source-text-is-still-used
  "The fallback still works when the text belongs to the form: an equal form
   that is not the cons the reader returned."
  (cl-sourcery:clear-registry)
  (cl-sourcery:activate)
  (unwind-protect
       (let ((cl-sourcery::*last-source-text* "(defun matching-fallback-fn () 2)"))
         (eval (list 'defun 'matching-fallback-fn '() 2))
         (is (string= "(defun matching-fallback-fn () 2)"
                      (cl-sourcery:source-entry-text
                       (cl-sourcery:get-source 'matching-fallback-fn)))))
    (cl-sourcery:deactivate)
    (fmakunbound 'matching-fallback-fn)))

(test activate-inside-a-binding-leaves-partial-capture
  "ACTIVATE inside a *READTABLE* binding (as from ASDF, LOAD or Swank) leaves
   capture :PARTIAL after the binding unwinds, and ACTIVATE does not repair it."
  (cl-sourcery:clear-registry)
  (let ((*readtable* *readtable*))
    (let ((*readtable* *readtable*))
      (cl-sourcery:activate)
      (is (eq :active (cl-sourcery:capture-status))))
    (unwind-protect
         (progn
           (is (eq :partial (cl-sourcery:capture-status)))
           (cl-sourcery:activate)
           (is (eq :partial (cl-sourcery:capture-status)) "activate stays a no-op when active"))
      (cl-sourcery:deactivate)))
  (is (eq :inactive (cl-sourcery:capture-status))))

(test with-source-capture-captures-verbatim-text-from-load
  (cl-sourcery:clear-registry)
  (let ((path (write-temp-source "scoped" *scoped-file-text*))
        (before *readtable*))
    (unwind-protect
         (progn
           (is (eq :inactive (cl-sourcery:capture-status)))
           (cl-sourcery:with-source-capture ()
             (is (eq :active (cl-sourcery:capture-status)))
             (load path))
           (is (string= *scoped-fn-text*
                        (cl-sourcery:source-entry-text (cl-sourcery:get-source 'scoped-capture-fn))))
           (is (eq :inactive (cl-sourcery:capture-status)) "activated here, so deactivated after")
           (is (eq before *readtable*)))
      (ignore-errors (delete-file path))
      (fmakunbound 'scoped-capture-fn))))

(test with-source-capture-repairs-partial-capture
  "When capture is :PARTIAL, WITH-SOURCE-CAPTURE still captures verbatim text,
   and leaves the existing activation in place afterwards."
  (cl-sourcery:clear-registry)
  (let ((path (write-temp-source "partial" *scoped-file-text*)))
    (let ((*readtable* *readtable*))
      (let ((*readtable* *readtable*))
        (cl-sourcery:activate))
      (unwind-protect
           (progn
             (is (eq :partial (cl-sourcery:capture-status)))
             (cl-sourcery:with-source-capture ()
               (load path))
             (is (string= *scoped-fn-text*
                          (cl-sourcery:source-entry-text (cl-sourcery:get-source 'scoped-capture-fn))))
             (is (eq :partial (cl-sourcery:capture-status)) "outer activation untouched"))
        (cl-sourcery:deactivate)
        (ignore-errors (delete-file path))
        (fmakunbound 'scoped-capture-fn)))))

(test with-source-capture-conforming-mode
  (cl-sourcery:clear-registry)
  (let ((path (write-temp-source "conforming" *scoped-file-text*)))
    (unwind-protect
         (progn
           (cl-sourcery:with-source-capture (:mode :conforming)
             (is (eq :active (cl-sourcery:capture-status)))
             (load path))
           (is (string= *scoped-fn-text*
                        (cl-sourcery:source-entry-text (cl-sourcery:get-source 'scoped-capture-fn))))
           (is (eq :inactive (cl-sourcery:capture-status))))
      (ignore-errors (delete-file path))
      (fmakunbound 'scoped-capture-fn))))
