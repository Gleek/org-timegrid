;;; org-timegrid-diary.el --- Edit managed Org recurrences -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Umar Ahmad

;; Author: Umar Ahmad <Gleek@users.noreply.github.com>
;; Assisted-by: Codex:gpt-5.6-sol
;; Maintainer: Umar Ahmad <Gleek@users.noreply.github.com>
;; Version: 0.1.1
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

;; Edit managed Org recurrences.

;;; Code:

(require 'cl-lib)
(require 'rx)
(require 'org-timegrid-org)

(declare-function org-timegrid-diary-custom "org-timegrid-diary-menu" (old start apply-rule))

(defcustom org-timegrid-diary-presets
  '(("Daily" :every (1 day))
    weekly month-day month-weekday last-weekday annual
    ("Every weekday (Monday to Friday)" :every (1 week) :weekdays (1 2 3 4 5)))
  "Presets for `org-timegrid-diary-repeat'.
The symbols `weekly', `month-day', `month-weekday', `last-weekday' and
`annual' derive their labels and rules from the start date.
The `last-weekday' preset appears only when the start is the last
occurrence of that weekday in its month.

Other entries are (LABEL :every (INTERVAL UNIT) ...).  Use a unique
string label, a positive integer interval and a unit of `day', `week',
`month' or `year'.  Weekly :weekdays lists day numbers and :week-start
takes one.  Day numbers run from 0 (Sunday) through 6 (Saturday).
:weekdays moves the start to the first matching day on or after the anchor.
Monthly :ordinal must match the anchor (1 through 5, or -1 for last).
Use :count or an inclusive :until to end a repeat.  :skip lists excluded
dates.  Use YYYY-MM-DD strings for dates.

Presets that require diary rules are shown when `diary-rrule' is available.
The label Custom… is reserved for the separate action, which appears
when diary rules are available, even if the preset list is empty."
  :group 'org-timegrid-org
  :type '(repeat
          (choice (const :tag "Weekly on the start weekday" weekly)
                  (const :tag "Monthly on the start day" month-day)
                  (const :tag "Monthly on the start weekday's ordinal" month-weekday)
                  (const :tag "Monthly on the last weekday" last-weekday)
                  (const :tag "Annually on the start date" annual)
                  (cons (string :tag "Label")
                        (plist :key-type symbol :value-type sexp)))))

(defconst org-timegrid-diary--frequencies
  '((day . DAILY) (week . WEEKLY) (month . MONTHLY) (year . YEARLY)))

(defun org-timegrid-diary--native-p ()
  "Return non-nil when native diary recurrence is available."
  (or (and (fboundp 'diary-rrule)
           (not (autoloadp (symbol-function 'diary-rrule))))
      (and (require 'diary-icalendar nil t)
           (fboundp 'diary-rrule))))

(defun org-timegrid-diary--date (stamp)
  "Read the Gregorian date from an Org timestamp STAMP."
  (unless (and (stringp stamp)
               (string-match
                (rx string-start (? "[") (group (= 4 digit)) "-"
                    (group (= 2 digit)) "-" (group (= 2 digit))
                    (or " " "]" string-end))
                stamp))
    (user-error "Expected a date in YYYY-MM-DD or inactive Org format"))
  (let ((date (mapcar (lambda (group) (string-to-number (match-string group stamp)))
                     '(2 3 1))))
    (unless (calendar-date-is-valid-p date)
      (user-error "Invalid date: %s" stamp))
    date))

(defun org-timegrid-diary--monthly-ordinal (date &optional last)
  "Return DATE's ordinal weekday, or -1 when LAST and it occurs last."
  (if (and last (> (+ (cadr date) 7)
                   (calendar-last-day-of-month (car date) (nth 2 date))))
      -1
    (1+ (floor (1- (cadr date)) 7))))

(defun org-timegrid-diary--rrule (spec)
  "Translate one recurrence SPEC to keyword arguments for `diary-rrule'."
  (cl-destructuring-bind (&key start every weekdays ordinal week-start until count skip) spec
    (pcase-let* ((`(,interval ,unit) (or every '(1 week)))
                 (start-date (org-timegrid-diary--date start))
                 (weekday (calendar-day-of-week start-date))
                 (frequency (alist-get unit org-timegrid-diary--frequencies))
                 (byday (if ordinal (list (cons weekday ordinal)) weekdays))
                 (last (and until (org-timegrid-diary--date until))))
      (unless (and frequency (integerp interval) (> interval 0))
        (user-error "Expected a positive interval in days, weeks, months or years"))
      (when (and weekdays
                 (not (and (eq unit 'week)
                           (cl-every (lambda (day) (and (integerp day) (<= 0 day 6)))
                                     weekdays)
                           (memq weekday weekdays))))
        (user-error "Weekly recurrence must include the start weekday"))
      (when (and ordinal
                 (not (and (eq unit 'month)
                           (eql ordinal (org-timegrid-diary--monthly-ordinal
                                         start-date (eql ordinal -1))))))
        (user-error "Monthly weekday pattern must match the start date"))
      (when (and count (or last (not (and (integerp count) (> count 0)))))
        (user-error "Choose a positive count or an end date"))
      (when (and last (< (calendar-absolute-from-gregorian last)
                         (calendar-absolute-from-gregorian start-date)))
        (user-error "The end date precedes the start date"))
      (list :start start-date
            :rule (append `((FREQ ,frequency) (INTERVAL ,interval))
                          (when byday `((BYDAY ,byday)))
                          (when week-start `((WKST ,week-start)))
                          (when count `((COUNT ,count)))
                          (when last `((UNTIL ,last))))
            :exclude (mapcar #'org-timegrid-diary--date skip)))))

(defun org-timegrid-diary--format-date (date)
  "Format Gregorian DATE as an ISO date."
  (pcase-let ((`(,month ,day ,year) date))
    (format "%04d-%02d-%02d" year month day)))

(defun org-timegrid-diary--monthly-options (date &optional include-day)
  "Return monthly choices for DATE, including its day of month if INCLUDE-DAY."
  (let* ((weekday (calendar-day-name date))
         (ordinal (org-timegrid-diary--monthly-ordinal date))
         (name (nth (1- ordinal) '("first" "second" "third" "fourth" "fifth"))))
    (append (when include-day (list (list (format "Day %d of the month" (cadr date)))))
            (list (cons (format "the %s %s" name weekday) ordinal))
            (when (eql -1 (org-timegrid-diary--monthly-ordinal date t))
              (list (cons (format "the last %s" weekday) -1))))))

(defun org-timegrid-diary--presets (date)
  "Return available recurrence choices for Gregorian DATE."
  (let ((native (org-timegrid-diary--native-p)))
    (append
     (cl-loop for entry in org-timegrid-diary-presets
              for preset =
              (pcase entry
                ('weekly
                 (list (format "Weekly on %s" (calendar-day-name date)) :every '(1 week)))
                ('month-day
                 (list (format "Monthly on day %d" (cadr date)) :every '(1 month)))
                ((or 'month-weekday 'last-weekday)
                 (let* ((options (org-timegrid-diary--monthly-options date))
                        (option (if (eq entry 'month-weekday) (car options) (rassq -1 options))))
                   (when option
                     (list (concat "Monthly on " (car option))
                           :every '(1 month) :ordinal (cdr option)))))
                ('annual
                 (list (format "Annually on %s %d" (calendar-month-name (car date)) (cadr date))
                       :every '(1 year)))
                ((pred consp)
                 (when (equal (car entry) "Custom…")
                   (user-error "The preset label Custom… is reserved"))
                 entry)
                (_ (user-error "Unknown repeat preset: %S" entry)))
              when (and preset (or native (org-timegrid-diary--org-repeater (cdr preset))))
              collect preset)
     (when native '(("Custom…"))))))

(defun org-timegrid-diary--read-rule (old start apply-rule)
  "Choose settings for START and pass them to APPLY-RULE.
OLD supplies defaults when editing a recurrence."
  (let* ((date (org-timegrid-diary--date start))
         (presets (or (org-timegrid-diary--presets date)
                      (user-error "No repeat choices are available")))
         (default (when old
                    (or (assoc "Custom…" presets)
                        (let ((unit (cadr (plist-get old :every))))
                          (seq-find (lambda (option)
                                      (eq unit (cadr (plist-get (cdr option) :every))))
                                    presets)))))
         (choice (completing-read "Repeat: " presets nil t nil nil
                                  (car (or default (car presets)))))
         (preset (cdr (assoc choice presets))))
    (if (equal choice "Custom…")
        (progn
          (unless (and (condition-case nil
                           (require 'transient nil t)
                         (file-missing nil))
                       (fboundp 'transient-scope))
            (user-error "Custom recurrence requires Transient 0.7.0 or later"))
          (require 'org-timegrid-diary-menu)
          (org-timegrid-diary-custom old start apply-rule))
      (when-let* ((weekdays (plist-get preset :weekdays))
                  (offset (cl-loop with weekday = (calendar-day-of-week date)
                                   for days below 7
                                   when (memq (mod (+ weekday days) 7) weekdays)
                                   return days)))
        (setq start (org-timegrid-diary--day-string
                     (+ (calendar-absolute-from-gregorian date) offset))))
      (funcall apply-rule
               (append (list :start start) preset
                       (unless (plist-member preset :skip)
                         (when-let* ((skip (plist-get old :skip))) (list :skip skip))))))))

(defun org-timegrid-diary--managed-rule (element)
  "Read the literal managed rule from ELEMENT without evaluating it."
  (pcase (read (substring (org-element-property :raw-value element) 3 -1))
    (`(diary-rrule :start ',start :rule ',rule . ,extra)
     (unless (and (cl-subsetp (mapcar #'car-safe rule) '(FREQ INTERVAL BYDAY WKST COUNT UNTIL))
                  (or (null extra) (pcase extra (`(:exclude ',_) t))))
       (user-error "Edit these recurrence settings directly in Org"))
     (let* ((unit (car (rassq (cadr (assq 'FREQ rule)) org-timegrid-diary--frequencies)))
            (spec (list :start (org-timegrid-diary--format-date start)
                        :every (list (or (cadr (assq 'INTERVAL rule)) 1) unit))))
       (when-let* ((days (cadr (assq 'BYDAY rule))))
         (pcase days
           ((and `((,day . ,ordinal))
                 (guard (and (eq unit 'month)
                             (eql day (calendar-day-of-week start)))))
            (setq spec (plist-put spec :ordinal ordinal)))
           (_ (setq spec (plist-put spec :weekdays days)))))
       (dolist (field '((WKST . :week-start) (UNTIL . :until) (COUNT . :count)))
         (when-let* ((value (cadr (assq (car field) rule))))
           (setq spec (plist-put spec (cdr field)
                                 (if (eq (car field) 'UNTIL)
                                     (org-timegrid-diary--format-date value) value)))))
       (when extra
         (setq spec (plist-put spec :skip
                               (mapcar #'org-timegrid-diary--format-date (cadr (cadr extra))))))
       (org-timegrid-diary--rrule spec)
       spec))
    (_ (user-error "Edit this diary expression directly in Org"))))

(defun org-timegrid-diary--expression (args)
  "Format native diary ARGS."
  (let ((exclude (plist-get args :exclude)))
    (format "(diary-rrule :start '%S :rule '%S%s)"
            (plist-get args :start) (plist-get args :rule)
            (if exclude (format " :exclude '%S" exclude) ""))))

(defun org-timegrid-diary--timestamp (spec start end all-day)
  "Format SPEC with the clock range START to END as an Org timestamp.
ALL-DAY omits the clock range."
  (org-timegrid-diary--format-timestamp
   (org-timegrid-diary--expression (org-timegrid-diary--rrule spec)) start end all-day))

(defun org-timegrid-diary--format-timestamp (expression start end all-day)
  "Wrap EXPRESSION in an Org timestamp with START and END unless ALL-DAY."
  (format "<%%%%%s%s>" expression
          (if all-day ""
            (format " %s-%s" (org-timegrid-org--format-clock (% start 1440))
                    (org-timegrid-org--format-clock (% end 1440))))))

(defun org-timegrid-diary--org-repeater (spec)
  "Return an Org repeater cookie when SPEC fits Org repeater syntax."
  (pcase-let* ((`(,interval ,unit) (plist-get spec :every))
               (weekdays (plist-get spec :weekdays))
               (suffix (alist-get unit '((day . "d") (week . "w")
                                        (month . "m") (year . "y")))))
    (when (and suffix (integerp interval) (> interval 0)
               (not (or (plist-get spec :until) (plist-get spec :count)
                        (plist-get spec :skip) (plist-get spec :ordinal)
                        (plist-get spec :week-start)))
               (null (cdr weekdays)))
      (format "+%d%s" interval suffix))))

(defun org-timegrid-diary--replacement (spec start end all-day)
  "Render SPEC with the duration and clock times from START, END and ALL-DAY."
  (let* ((args (org-timegrid-diary--rrule spec))
         (date (plist-get args :start))
         (duration (- end start)))
    (if-let* ((cookie (org-timegrid-diary--org-repeater spec)))
        (let* ((start (+ (* 1440 (calendar-absolute-from-gregorian date)) (% start 1440)))
               (end (+ start duration))
               (range (if all-day (org-timegrid-org--format-all-day-range start end)
                        (org-timegrid-org--format-range start end)))
               (close (string-search ">" range)))
          (concat (substring range 0 close) " " cookie (substring range close)))
      (unless (org-timegrid-diary--native-p)
        (user-error "This recurrence requires diary-rrule"))
      (unless (<= 1 duration 1440)
        (user-error "Managed diary blocks can span at most 24 hours"))
      (org-timegrid-diary--format-timestamp
       (org-timegrid-diary--expression args) start end all-day))))

(defconst org-timegrid-diary--property "TIMEGRID_DIARY"
  "Local Org property listing diary rules and times managed by Timegrid.")

(defun org-timegrid-diary--at-property-p ()
  "Return non-nil when point is on the managed diary property."
  (and (org-at-property-p)
       (equal (upcase (match-string-no-properties 2)) org-timegrid-diary--property)))

(defun org-timegrid-diary--remove-property-stamp (raw)
  "Remove RAW at point from the managed diary property."
  (let ((start (point))
        (end (+ (point) (length raw))))
    (cond
     ((save-excursion (goto-char end) (looking-at " | "))
      (delete-region start (+ end 3)))
     ((looking-back " | " (line-beginning-position))
      (delete-region (- start 3) end))
     ((equal raw (org-entry-get nil org-timegrid-diary--property))
      (org-entry-delete nil org-timegrid-diary--property))
     (t (delete-region start end)))))

(defun org-timegrid-diary--element (event)
  "Return EVENT's source timestamp after checking that it is still editable."
  (let ((marker (plist-get (org-timegrid-event-source event) :marker)))
    (unless (and (markerp marker) (marker-buffer marker))
      (user-error "The source timestamp marker is no longer live"))
    (when (and (plist-get (org-timegrid-event-metadata event) :diary)
               (not (org-timegrid-diary--managed-p event)))
      (user-error "Edit this diary expression directly in Org"))
    (with-current-buffer (marker-buffer marker)
      (let ((element (save-excursion (org-timegrid-org--timestamp-at-marker marker))))
        (org-timegrid-org--validate-event-source event element)
        element))))

(defun org-timegrid-diary--write (event replacement)
  "Replace EVENT with REPLACEMENT, or remove its managed rule when nil.
Return the end position when REPLACEMENT is written in place."
  (let* ((marker (plist-get (org-timegrid-event-source event) :marker))
         (element (org-timegrid-diary--element event))
         (begin (org-element-property :begin element))
         (raw (org-element-property :raw-value element))
         (property (plist-get (org-timegrid-event-metadata event) :diary))
         (diary (and replacement (string-prefix-p "<%%(diary-rrule " replacement))))
    (if (equal raw replacement)
        (+ begin (length raw))
      (org-timegrid-org--with-edit marker
        (goto-char begin)
        (cond
         ((and property (not diary))
          (org-timegrid-diary--remove-property-stamp raw)
          (org-back-to-heading t)
          (when replacement (org-end-of-meta-data t))
          (set-marker marker (point))
          (when replacement (insert replacement "\n")))
         ((and diary (not property))
          (let ((rules (split-string (or (org-entry-get nil org-timegrid-diary--property) "")
                                     " | " t)))
            (when (member replacement rules)
              (user-error "An identical diary timestamp already exists in this Org entry"))
            (delete-region begin (+ begin (length raw)))
            (org-entry-put nil org-timegrid-diary--property
                           (string-join (append rules (list replacement)) " | "))))
         (t
          (delete-region begin (+ begin (length raw)))
          (insert replacement)
          (point)))))))

(defun org-timegrid-diary--managed-p (event)
  "Return non-nil when EVENT is a native rule in TIMEGRID_DIARY."
  (let* ((metadata (org-timegrid-event-metadata event))
         (raw (plist-get metadata :raw-value))
         (marker (plist-get (org-timegrid-event-source event) :marker)))
    (and (plist-get metadata :diary)
         (stringp raw) (string-prefix-p "<%%(diary-rrule " raw)
         (markerp marker) (marker-buffer marker)
         (org-with-point-at marker (org-timegrid-diary--at-property-p)))))

(defun org-timegrid-diary--read-scope (prompt &optional series-only)
  "Read a diary edit scope using PROMPT, omitting single edits if SERIES-ONLY."
  (let* ((choices '(("Just this" . this) ("This and future" . future) ("All" . all)))
         (choices (if series-only (cdr choices) choices)))
    (cdr (assoc (completing-read prompt choices nil t nil nil (caar choices))
                choices))))

(defun org-timegrid-diary--day-string (day)
  "Format absolute Gregorian DAY as an ISO date."
  (org-timegrid-diary--format-date (calendar-gregorian-from-absolute day)))

(defun org-timegrid-diary--absolute-day (stamp)
  "Convert ISO or Org date STAMP to an absolute Gregorian day."
  (calendar-absolute-from-gregorian (org-timegrid-diary--date stamp)))

(defun org-timegrid-diary--shift-rule (spec days &optional keep-weekdays)
  "Shift SPEC by DAYS.  KEEP-WEEKDAYS reanchors without changing its pattern."
  (unless (zerop days)
    (pcase-let* ((`(,interval ,unit) (plist-get spec :every))
                 (start (+ (org-timegrid-diary--absolute-day (plist-get spec :start)) days))
                 (date (calendar-gregorian-from-absolute start))
                 (weekdays (plist-get spec :weekdays))
                 (shift (lambda (stamp)
                          (org-timegrid-diary--day-string
                           (+ (org-timegrid-diary--absolute-day stamp) days)))))
      (setq spec (plist-put spec :start (org-timegrid-diary--day-string start)))
      (unless keep-weekdays
        (when-let* ((until (plist-get spec :until)))
          (setq spec (plist-put spec :until (funcall shift until))))
        (when-let* ((skip (plist-get spec :skip)))
          (setq spec (plist-put spec :skip (mapcar shift skip))))
        (when weekdays
          (setq spec (plist-put spec :weekdays
                                (sort (mapcar (lambda (day) (mod (+ day days) 7)) weekdays)
                                      #'<)))
          (when (> interval 1)
            (setq spec (plist-put spec :week-start
                                  (mod (+ (or (plist-get spec :week-start) 1) days) 7)))))
        (when-let* (((eq unit 'month)) (ordinal (plist-get spec :ordinal)))
          (setq spec (plist-put spec :ordinal
                               (org-timegrid-diary--monthly-ordinal date (eql ordinal -1))))))))
  spec)

(defun org-timegrid-diary--prefix (spec day)
  "Return a copy of SPEC ending before DAY, or nil at the anchor."
  (when (< (org-timegrid-diary--absolute-day (plist-get spec :start)) day)
    (let ((prefix (copy-sequence spec)))
      (setq prefix (plist-put prefix :count nil)
            prefix (plist-put prefix :until (org-timegrid-diary--day-string (1- day))))
      (plist-put prefix :skip
                 (seq-filter (lambda (stamp) (< (org-timegrid-diary--absolute-day stamp) day))
                             (plist-get prefix :skip))))))

(defun org-timegrid-diary--restart-rule (spec day)
  "Start SPEC on or after DAY, preserving the chosen repeat days."
  (let* ((date (org-timegrid-diary--date (plist-get spec :start)))
         (anchor (calendar-absolute-from-gregorian date))
         (weekday (calendar-day-of-week date))
         (weekdays (or (plist-get spec :weekdays) (list weekday)))
         (ordinal (plist-get spec :ordinal))
         (unit (cadr (plist-get spec :every))))
    (when (< anchor day)
      (setq anchor
            (cl-loop for next from day
                     for candidate = (calendar-gregorian-from-absolute next)
                     when (pcase unit
                            ('week (memq (calendar-day-of-week candidate) weekdays))
                            ('month (if ordinal
                                        (and (= (calendar-day-of-week candidate) weekday)
                                             (= (org-timegrid-diary--monthly-ordinal
                                                 candidate (= ordinal -1)) ordinal))
                                      (= (cadr candidate) (cadr date))))
                            ('year (and (= (car candidate) (car date))
                                        (= (cadr candidate) (cadr date))))
                            (_ t))
                     return next)))
    (setq spec (plist-put (copy-sequence spec) :start (org-timegrid-diary--day-string anchor)))
    (plist-put spec :skip
               (seq-filter (lambda (stamp) (>= (org-timegrid-diary--absolute-day stamp) anchor))
                           (plist-get spec :skip)))))

(defun org-timegrid-diary--count-before (prefix)
  "Count occurrences in PREFIX, using the same recurrence engine as Agenda."
  (if (null prefix)
      0
    (let* ((args (org-timegrid-diary--rrule prefix))
           (first (calendar-absolute-from-gregorian (plist-get args :start)))
           (last (org-timegrid-diary--absolute-day (plist-get prefix :until)))
           (expression (org-timegrid-diary--expression args)))
      (cl-loop for day from first to last
               count (org-diary-sexp-entry expression "occurrence"
                                          (calendar-gregorian-from-absolute day))))))

(defun org-timegrid-diary--event-stamp (spec event)
  "Format SPEC with EVENT's original time range."
  (org-timegrid-diary--timestamp spec (org-timegrid-event-start event)
                                (org-timegrid-event-end event)
                                (org-timegrid-event-all-day event)))

(defun org-timegrid-diary--skip-occurrence (spec event)
  "Return SPEC's timestamp with EVENT excluded, or nil for the last entry."
  (let* ((count (plist-get spec :count))
         (day (floor (org-timegrid-event-start event) 1440))
         (stamp (org-timegrid-diary--day-string day)))
    (unless (eql count 1)
      (unless (member stamp (plist-get spec :skip))
        (setq spec (plist-put spec :skip (cons stamp (plist-get spec :skip))))
        ;; COUNT excludes skipped dates from its total.
        (when count
          (setq spec (plist-put spec :count (1- count)))))
      (org-timegrid-diary--event-stamp spec event))))

(defun org-timegrid-diary--insert-occurrence (event start end all-day)
  "Insert one ordinary timestamp for EVENT between START and END."
  (let ((source (org-timegrid-event-source event)))
    (org-timegrid-org--event-id
     (plist-get source :file)
     (org-timegrid-org--add-range (plist-get source :marker) start end all-day)
     'timestamp)))

(defun org-timegrid-diary--split (spec event start end all-day)
  "Split SPEC before EVENT and give the future segment START to END."
  (let* ((day (floor (org-timegrid-event-start event) 1440))
         (target (floor start 1440))
         (prefix (org-timegrid-diary--prefix spec day))
         (count (plist-get spec :count))
         (prior (and count (org-timegrid-diary--count-before prefix)))
         (weekdays (plist-get spec :weekdays))
         ;; Reanchor a weekly suffix without moving its usual weekdays when possible.
         (keep-weekdays (memq (calendar-day-of-week
                              (calendar-gregorian-from-absolute target))
                             weekdays))
         (suffix (copy-sequence spec)))
    (setq suffix
          (plist-put suffix :skip
                     (seq-filter (lambda (stamp) (>= (org-timegrid-diary--absolute-day stamp) day))
                                 (plist-get suffix :skip)))
          suffix (plist-put suffix :start (org-timegrid-diary--day-string day)))
    (when count
      (setq suffix (plist-put suffix :count (- count prior))))
    (setq suffix (org-timegrid-diary--shift-rule suffix (- target day) keep-weekdays))
    (when keep-weekdays
      (setq suffix (plist-put suffix :skip
                              (remove (org-timegrid-diary--day-string target)
                                      (plist-get suffix :skip))))
      (when-let* ((until (plist-get suffix :until)))
        (when (< (org-timegrid-diary--absolute-day until) target)
          (setq suffix (plist-put suffix :until (org-timegrid-diary--day-string target))))))
    (cons (when (and prefix (not (eql prior 0)))
            (org-timegrid-diary--event-stamp prefix event))
          (org-timegrid-diary--timestamp suffix start end all-day))))

(defun org-timegrid-diary--edit (event start end time-kind)
  "Edit EVENT over START to END, prompting for the recurrence scope."
  (let* ((old-start (org-timegrid-event-start event))
         (old-end (org-timegrid-event-end event))
         (all-day (if time-kind (eq time-kind 'all-day)
                    (org-timegrid-event-all-day event)))
         (day (floor start 1440)))
    (unless (and (= start old-start) (= end old-end)
                 (eq all-day (org-timegrid-event-all-day event)))
      (let* ((scope (org-timegrid-diary--read-scope "Change repeating block: "))
             (spec (org-timegrid-diary--managed-rule (org-timegrid-diary--element event))))
        (unless (and (< start end)
                     (or (eq scope 'this) (<= (- end start) 1440))
                     (or (not all-day) (org-timegrid-org--all-day-range-p start end)))
          (user-error "Diary rules need a valid range of at most 24 hours"))
        (pcase-let* ((`(,prefix . ,suffix)
                      (pcase scope
                        ('this (cons nil (org-timegrid-diary--skip-occurrence spec event)))
                        ('future (org-timegrid-diary--split spec event start end all-day))
                        ('all (cons nil (org-timegrid-diary--timestamp
                                         (org-timegrid-diary--shift-rule
                                          spec (- day (floor old-start 1440)))
                                         start end all-day)))))
                     (single (eq scope 'this))
                     (id (org-timegrid-org--transaction
                          (lambda ()
                            (let ((position (org-timegrid-diary--write
                                             event (if prefix (concat prefix " | " suffix) suffix))))
                              (if single
                                  (org-timegrid-diary--insert-occurrence event start end all-day)
                                (list (org-timegrid-org--event-id
                                       (plist-get (org-timegrid-event-source event) :file)
                                       (- position (length suffix)) 'diary)
                                      day 0)))))))
          (setf (org-timegrid-event-id event) id
                (plist-get (org-timegrid-event-metadata event) :reload-after-edit) t))))))

(defun org-timegrid-diary--previous-deletion (event)
  "Return the deletion recorded for EVENT in the current transaction."
  (when org-timegrid-org--transaction-deletions
    (let ((diary (gethash 'diary org-timegrid-org--transaction-deletions)))
      (and diary (gethash (car (org-timegrid-event-id event)) diary)))))

(defun org-timegrid-diary--delete (event)
  "Delete a diary occurrence of EVENT according to the requested scope."
  (let* ((previous (org-timegrid-diary--previous-deletion event))
         (scope (or (car previous) (org-timegrid-diary--read-scope "Delete repeating block: ")))
         (day (floor (org-timegrid-event-start event) 1440)))
    (unless (or (eq (car previous) 'all)
                (and (eq scope 'future) previous (>= day (nth 2 previous))))
      (let* ((event (org-timegrid-event-snapshot event))
             (raw (when previous
                    (setf (plist-get (org-timegrid-event-metadata event) :raw-value)
                          (nth 1 previous))))
             (spec (org-timegrid-diary--managed-rule (org-timegrid-diary--element event)))
             (replacement (pcase scope
                            ('this (org-timegrid-diary--skip-occurrence spec event))
                            ('future (when-let* ((prefix (org-timegrid-diary--prefix spec day)))
                                       (org-timegrid-diary--event-stamp prefix event))))))
        (unless (and previous (equal raw replacement))
          (org-timegrid-diary--write event replacement))
        (when org-timegrid-org--transaction-deletions
          (let ((table (or (gethash 'diary org-timegrid-org--transaction-deletions)
                           (puthash 'diary (make-hash-table :test #'equal)
                                    org-timegrid-org--transaction-deletions))))
            (puthash (car (org-timegrid-event-id event))
                     (if replacement (list scope replacement day) (list 'all))
                     table)))))))

;;;###autoload
(defun org-timegrid-diary-repeat ()
  "Set or edit a recurrence for the selected block."
  (interactive)
  (let* ((block (org-timegrid--selected-block))
         (event (org-timegrid-block-event block))
         (kind (and event (plist-get (org-timegrid-event-source event) :kind))))
    (unless (and (eq org-timegrid--backend org-timegrid-org-backend)
                 (memq kind '(timestamp diary)))
      (user-error "Select a plain Org timestamp or managed diary block"))
    (let* ((element (org-timegrid-diary--element event))
           (repeater (org-element-property :repeater-type element))
           (unit (org-element-property :repeater-unit element))
           (all-day (org-timegrid-event-all-day event))
           (minutes (if all-day #'org-timegrid-org--timestamp-all-day-minutes
                      #'org-timegrid-org--timestamp-minutes))
           (start (if repeater (funcall minutes element nil)
                    (org-timegrid-event-start event)))
           (end (if repeater (funcall minutes element t)
                  (org-timegrid-event-end event)))
           (old (cond ((eq kind 'diary) (org-timegrid-diary--managed-rule element))
                      (repeater (list :every
                                      (list (org-element-property :repeater-value element)
                                            unit)))))
           (anchor (or (plist-get old :start)
                       (org-timegrid-diary--day-string (floor start 1440))))
           (day (floor (org-timegrid-event-start event) 1440))
           (prefix (and (eq kind 'diary) (org-timegrid-diary--prefix old day))))
      (when (and repeater
                 (not (and (eq repeater 'cumulate) (memq unit '(day week month year)))))
        (user-error "Edit this Org repeater directly in the source"))
      (let ((calendar (current-buffer)))
        (org-timegrid-diary--read-rule
         old anchor
         (lambda (spec)
           (when prefix (org-timegrid-diary--rrule spec))
           (let ((replacement
                  (if (and prefix (eq (org-timegrid-diary--read-scope "Change recurrence: " t)
                                      'future))
                      (concat (org-timegrid-diary--event-stamp prefix event) " | "
                              (org-timegrid-diary--timestamp
                               (org-timegrid-diary--restart-rule spec day) start end all-day))
                    (org-timegrid-diary--replacement spec start end all-day))))
             (org-timegrid-diary--write event replacement)
             (when (buffer-live-p calendar)
               (with-current-buffer calendar
                 (org-timegrid--refresh-data)))
             (message "Recurrence saved"))))))))


(provide 'org-timegrid-diary)
;;; org-timegrid-diary.el ends here
