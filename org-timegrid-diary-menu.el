;;; org-timegrid-diary-menu.el --- Custom recurrence menu -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Umar Ahmad

;; Author: Umar Ahmad <Gleek@users.noreply.github.com>
;; Assisted-by: Codex:gpt-5.6-sol
;; Maintainer: Umar Ahmad <Gleek@users.noreply.github.com>
;; Version: 0.1.2
;; Keywords: calendar, outlines, convenience
;; URL: https://github.com/Gleek/org-timegrid

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Custom recurrence menu.

;;; Code:

(require 'transient)
(require 'crm)
(require 'org-timegrid-diary)

(defun org-timegrid-diary-menu--get (key)
  "Return KEY from the current draft."
  (plist-get (car (transient-scope)) key))

(defun org-timegrid-diary-menu--set (key value)
  "Set KEY to VALUE in the draft."
  (setf (plist-get (car (transient-scope)) key) value))

(defun org-timegrid-diary-menu--start ()
  (interactive)
  (let ((stamp (read-string "Starts (YYYY-MM-DD): "
                            (org-timegrid-diary-menu--get :start))))
    (org-timegrid-diary--date stamp)
    (org-timegrid-diary-menu--set :start stamp)))

(defun org-timegrid-diary-menu--interval ()
  (interactive)
  (pcase-let* ((`(,interval ,unit) (org-timegrid-diary-menu--get :every))
               (new (read-number "Repeat interval: " interval)))
    (unless (and (integerp new) (> new 0))
      (user-error "Enter a positive integer"))
    (org-timegrid-diary-menu--set :every (list new unit))))

(defun org-timegrid-diary-menu--unit ()
  (interactive)
  (pcase-let* ((`(,interval ,unit) (org-timegrid-diary-menu--get :every))
               (new (intern (completing-read "Repeat unit: " '("day" "week" "month" "year")
                                             nil t nil nil (symbol-name unit)))))
    (org-timegrid-diary-menu--set :every (list interval new))
    (unless (eq new 'week)
      (org-timegrid-diary-menu--set :weekdays nil)
      (org-timegrid-diary-menu--set :week-start nil))
    (unless (eq new 'month)
      (org-timegrid-diary-menu--set :ordinal nil))))

(defun org-timegrid-diary-menu--monthly-label (options)
  "Return the selected monthly label from OPTIONS, if available."
  (car (rassq (org-timegrid-diary-menu--get :ordinal) options)))

(defun org-timegrid-diary-menu--weekdays (date)
  "Return the chosen weekday names, defaulting to DATE's weekday."
  (mapcar (lambda (day) (aref calendar-day-name-array day))
          (or (org-timegrid-diary-menu--get :weekdays)
              (list (calendar-day-of-week date)))))

(defun org-timegrid-diary-menu--repeat-on ()
  (interactive)
  (let ((date (org-timegrid-diary--date (org-timegrid-diary-menu--get :start)))
        (names (append calendar-day-name-array nil)))
    (pcase (cadr (org-timegrid-diary-menu--get :every))
      ('week
       (let* ((crm-separator "[ \t]*,[ \t]*")
              (chosen (completing-read-multiple
                       "Repeat on (comma separated): " names nil t
                       (string-join (org-timegrid-diary-menu--weekdays date) ","))))
         (org-timegrid-diary-menu--set
          :weekdays (mapcar (lambda (name) (cl-position name names :test #'equal)) chosen))))
      ('month
       (let* ((options (org-timegrid-diary--monthly-options date t))
              (choice (completing-read "Repeat on: " options nil t nil nil
                                       (org-timegrid-diary-menu--monthly-label options))))
         (org-timegrid-diary-menu--set :ordinal (cdr (assoc choice options)))))
      (_ (user-error "Choose week or month to select repeat days")))))

(defun org-timegrid-diary-menu--repeat-on-label ()
  "Describe the draft's repeat days."
  (let ((date (org-timegrid-diary--date (org-timegrid-diary-menu--get :start))))
    (concat "Repeat on: "
            (pcase (cadr (org-timegrid-diary-menu--get :every))
              ('week (string-join (org-timegrid-diary-menu--weekdays date) ", "))
              ('month (or (org-timegrid-diary-menu--monthly-label
                           (org-timegrid-diary--monthly-options date t))
                          "Choose a day for this start date"))))))

(defun org-timegrid-diary-menu--recurrence-children (children)
  "Add the day chooser to the recurrence column's CHILDREN when applicable."
  (if (memq (cadr (org-timegrid-diary-menu--get :every)) '(week month))
      (append children
              (list (transient-parse-suffix
                     'org-timegrid-diary-custom
                     '("p" (lambda () (org-timegrid-diary-menu--repeat-on-label))
                       org-timegrid-diary-menu--repeat-on :transient t))))
    children))

(defun org-timegrid-diary-menu--end ()
  (interactive)
  (let* ((old-until (org-timegrid-diary-menu--get :until))
         (old-count (org-timegrid-diary-menu--get :count))
         (choice (completing-read
                  "Ends: " '("Never" "On date" "After occurrences") nil t nil nil
                  (cond (old-until "On date") (old-count "After occurrences") (t "Never"))))
         (until (when (equal choice "On date")
                  (org-read-date nil nil nil "End date (inclusive)"
                                 (and old-until (org-time-string-to-time old-until)))))
         (count (when (equal choice "After occurrences")
                  (read-number "Occurrences: " (or old-count 13)))))
    (org-timegrid-diary-menu--set :until until)
    (org-timegrid-diary-menu--set :count count)))

(defun org-timegrid-diary-menu--skip ()
  (interactive)
  (let ((dates (split-string
                (read-string "Skip dates (comma separated): "
                             (string-join (org-timegrid-diary-menu--get :skip) ", "))
                "," t "[[:space:]]+")))
    (mapc #'org-timegrid-diary--date dates)
    (org-timegrid-diary-menu--set :skip dates)))

(defun org-timegrid-diary-menu--apply ()
  (interactive)
  (let ((scope (transient-scope)))
    (condition-case err
        (funcall (cdr scope) (car scope))
      (user-error
       (transient-setup 'org-timegrid-diary-custom nil nil :scope scope)
       (message "%s" (error-message-string err))))))

(transient-define-prefix org-timegrid-diary-custom (old start apply-rule)
  "Edit a custom recurrence and call APPLY-RULE with the completed draft."
  :refresh-suffixes t
  [["Recurrence" :setup-children org-timegrid-diary-menu--recurrence-children
    ("s" (lambda () (format "Starts: %s" (org-timegrid-diary-menu--get :start)))
     org-timegrid-diary-menu--start :transient t)
    ("i" (lambda () (format "Interval: %s" (car (org-timegrid-diary-menu--get :every))))
     org-timegrid-diary-menu--interval :transient t)
    ("u" (lambda () (format "Unit: %s" (cadr (org-timegrid-diary-menu--get :every))))
     org-timegrid-diary-menu--unit :transient t)]
   ["Limits"
    ("e" (lambda () (concat "Ends: "
                           (or (org-timegrid-diary-menu--get :until)
                               (when-let* ((count (org-timegrid-diary-menu--get :count)))
                                 (format "After %s occurrences" count))
                               "Never")))
     org-timegrid-diary-menu--end :transient t)
    ("x" (lambda () (format "Skip: %s" (if-let* ((dates (org-timegrid-diary-menu--get :skip)))
                                          (string-join dates ", ")
                                        "None")))
     org-timegrid-diary-menu--skip :transient t)]]
  [("RET" "Apply" org-timegrid-diary-menu--apply)]
  (interactive)
  (let ((spec (copy-sequence old)))
    (setq spec (plist-put spec :start start)
          spec (plist-put spec :every (or (plist-get spec :every) '(1 week))))
    (transient-setup 'org-timegrid-diary-custom nil nil :scope (cons spec apply-rule))))

(provide 'org-timegrid-diary-menu)
;;; org-timegrid-diary-menu.el ends here
