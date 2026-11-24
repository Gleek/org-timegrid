;;; org-timegrid-test.el --- Tests for org-timegrid -*- lexical-binding: t; -*-

(require 'ert)
(require 'org-timegrid-test-support
         (expand-file-name "org-timegrid-test-support.el"
                           (file-name-directory load-file-name)))
(require 'org-timegrid-org)
(require 'org-timegrid-agenda)

(ert-deftest org-timegrid-test-quick-add-new-and-existing ()
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Existing\n:PROPERTIES:\n:EFFORT: 0:45\n:END:\n")
    (let* ((source (current-buffer))
           (marker (copy-marker (point-min)))
           (start (+ (* 1440 (calendar-absolute-from-gregorian '(11 13 2026))) 540))
           (org-timegrid-default-duration-minutes 30)
           (org-timegrid-org-capture-template
            '(:target file :template "* %{title}\n%{time-range}\n%?"))
           (org-timegrid-org-after-create-hook nil)
           (org-timegrid-org-auto-save nil)
           (org-timegrid-org--undo-transactions nil)
           (org-timegrid-org--redo-transactions nil))
      (cl-letf (((symbol-function 'org-timegrid-org--files) (lambda () '("test.org")))
                ((symbol-function 'find-file-noselect) (lambda (&rest _) source))
                ((symbol-function 'org-timegrid-org--refresh-clocks) #'ignore))
        (org-timegrid-org-quick-add '("New task") start)
        (should (string-match-p "\\* New task\n<2026-11-13 Fri 09:00-09:30>"
                                (buffer-string)))
        (org-timegrid-org-quick-add (cons "Existing" marker) start)
        (should (string-match-p "<2026-11-13 Fri 09:30-10:00>" (buffer-string)))
        (should (= (how-many "^\\* TODO Existing" (point-min) (point-max)) 1))))))

(ert-deftest org-timegrid-test-quick-add-duration ()
  (with-temp-buffer
    (org-mode)
    (insert "* One\n<2026-11-13 Fri 09:00>\n* Two\n<2026-11-13 Fri 09:30>\n* Recurring\n<2026-11-06 Fri 10:15-10:45 +1w>\n* TODO Task\n")
    (re-search-backward "^\\* TODO")
    (let ((source (current-buffer))
          (marker (point-marker))
          (start (+ (* 1440 (calendar-absolute-from-gregorian '(11 13 2026))) 540))
          (org-timegrid-default-duration-minutes 30)
          (org-timegrid-org-auto-save nil)
          (org-timegrid-org--undo-transactions nil)
          (org-timegrid-org--redo-transactions nil))
      (cl-letf (((symbol-function 'org-timegrid-org--files) (lambda () '("test.org")))
                ((symbol-function 'find-file-noselect) (lambda (&rest _) source))
                ((symbol-function 'org-timegrid-org--refresh-clocks) #'ignore))
        (org-timegrid-org-quick-add (cons "Task" marker) start)
        (should (string-match-p "<2026-11-13 Fri 10:45-11:15>" (buffer-string)))
        (goto-char marker)
        (org-set-property "EFFORT" "0:15")
        ;; Explicit session lengths win; neither effort nor child tasks count.
        (org-end-of-meta-data t)
        (insert "<2026-11-14 Sat 08:00-08:15>\n** Child\n<2026-11-12 Thu 09:00-10:00>\n")
        (org-timegrid-org-quick-add (cons "Task" marker) start)
        (should (string-match-p "<2026-11-13 Fri 10:00-10:15>" (buffer-string)))
        (org-timegrid-org-quick-add (cons "Task" marker) start)
        (should (string-match-p "<2026-11-13 Fri 11:15-11:30>" (buffer-string)))
        (goto-char marker)
        (org-delete-property "EFFORT")
        (org-end-of-meta-data t)
        (insert "<2026-11-15 Sun 08:00>\n")
        (org-timegrid-org-quick-add (cons "Task" marker) start)
        (should (string-match-p "<2026-11-13 Fri 11:30-11:45>" (buffer-string)))
        (should (= (how-many "^\\* TODO Task" (point-min) (point-max)) 1))))))

(ert-deftest org-timegrid-test-quick-add-start-modes ()
  (with-temp-buffer
    (let* ((today (* 1440 (calendar-absolute-from-gregorian '(11 13 2026))))
           (tomorrow (+ today 1440))
           (major-mode 'org-timegrid-mode)
           (org-timegrid--state
            (org-timegrid--calendar-state-create
             :week-start (/ tomorrow 1440) :cursor-visible t
             :cursor (org-timegrid--cursor-state-create
                      :surface 'grid :day 0 :minute 840)))
           (org-timegrid-slot-minutes 15)
           (org-timegrid-default-duration-minutes 30)
           created query)
      (cl-letf (((symbol-function 'decode-time)
                 (lambda (&rest _) '(1 0 9 13 11 2026 5 nil nil)))
                ((symbol-function 'org-timegrid-org-read-entry)
                 (lambda (&optional _) '(("Task"))))
                ((symbol-function 'org-timegrid-org--list-events)
                 (lambda (start end)
                   (setq query (list start end))
                   (list (org-timegrid-event-create
                          :start (+ tomorrow 840) :end (+ tomorrow 870)))))
                ((symbol-function 'org-timegrid-org--create-event)
                 (lambda (&rest args) (setq created args)))
                ((symbol-function 'org-timegrid-org--refresh-clocks) #'ignore))
        ;; Explicit times are preserved, including past and off-grid times.
        (org-timegrid-org-quick-add '("Task") (+ tomorrow 487))
        (should (= (nth 1 created) (+ tomorrow 487)))
        (should (equal query (list tomorrow (+ tomorrow 1440))))
        ;; Interactive use respects the visible cursor and skips occupied time.
        (call-interactively #'org-timegrid-org-quick-add)
        (should (= (nth 1 created) (+ tomorrow 870)))
        ;; Programmatic nil means now even when a cursor is visible.
        (org-timegrid-org-quick-add '("Task"))
        (should (= (nth 1 created) (+ today 555)))
        (setf (org-timegrid--calendar-state-cursor-visible org-timegrid--state) nil)
        (call-interactively #'org-timegrid-org-quick-add)
        (should (= (nth 1 created) (+ today 555)))
        ;; The all-day rail does not select a time for quick-add.
        (setf (org-timegrid--calendar-state-cursor-visible org-timegrid--state) t
              (org-timegrid--cursor-state-surface (org-timegrid--cursor)) 'rail)
        (call-interactively #'org-timegrid-org-quick-add)
        (should (= (nth 1 created) (+ today 555)))
        (setq created nil)
        (should-error (org-timegrid-org-quick-add '("Task") (+ tomorrow 1425))
                      :type 'user-error)
        (should-not created)))))

(ert-deftest org-timegrid-test-quick-add-no-room ()
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task\n")
    (let ((marker (copy-marker (point-min)))
          (before (buffer-string))
          (org-timegrid-slot-minutes 15)
          (org-timegrid-default-duration-minutes 30))
      (cl-letf (((symbol-function 'decode-time)
                 (lambda (&rest _) '(1 45 23 13 11 2026 5 nil nil)))
                ((symbol-function 'org-timegrid-org--list-events) (lambda (&rest _) nil)))
        (should-error (org-timegrid-org-quick-add (cons "Task" marker)) :type 'user-error)
        (should (equal before (buffer-string)))))))

(ert-deftest org-timegrid-test-quick-add-bulk-and-undo ()
  (with-temp-buffer
    (org-mode)
    (buffer-enable-undo)
    (insert "* TODO Existing\n<2026-11-12 Thu 09:00-09:45>\n")
    (let* ((source (current-buffer))
           (marker (copy-marker (point-min)))
           (before (buffer-string))
           (day (* 1440 (calendar-absolute-from-gregorian '(11 13 2026))))
           (entries (list (cons "Existing" marker) '("New task")))
           (org-timegrid-default-duration-minutes 30)
           (org-timegrid-org-capture-template
            '(:target file :template "* %{title}\n%{time-range}\n%?"))
           (org-timegrid-org-after-create-hook nil)
           (org-timegrid-org-auto-save nil)
           (org-timegrid-org--undo-transactions nil)
           (org-timegrid-org--redo-transactions nil))
      (cl-letf (((symbol-function 'org-timegrid-org-read-entry)
                 (lambda (multiple) (should multiple) entries))
                ((symbol-function 'find-file-noselect) (lambda (&rest _) source))
                ((symbol-function 'org-timegrid-org--list-events)
                 (lambda (&rest _)
                   (list (org-timegrid-event-create
                          :start (+ day 600) :end (+ day 630)))))
                ((symbol-function 'org-timegrid-org--refresh-clocks) #'ignore))
        (org-timegrid-org-quick-add nil (+ day 540))
        (should (string-match-p "<2026-11-13 Fri 09:00-09:45>" (buffer-string)))
        (should (string-match-p "\\* New task\n<2026-11-13 Fri 10:30-11:00>"
                                (buffer-string)))
        (should (= (length org-timegrid-org--undo-transactions) 1))
        (org-timegrid-org--undo nil nil)
        (should (equal before (buffer-string)))
        ;; The first task fits, but failure on the second rolls it back.
        (should-error (org-timegrid-org-quick-add entries (+ day 1380))
                      :type 'user-error)
        (should (equal before (buffer-string)))
        (should-not org-timegrid-org--undo-transactions)
        (setq entries nil)
        (should-error (org-timegrid-org-quick-add nil (+ day 540))
                      :type 'user-error)))))

(ert-deftest org-timegrid-test-next-free-slot-duration ()
  (let ((events (list (org-timegrid-event-create :start 540 :end 570)
                      (org-timegrid-event-create :start 570 :end 600)
                      (org-timegrid-event-create :start 615 :end 645))))
    (should (= (org-timegrid-next-free-slot events 540 1440 30) 645))
    (should (= (org-timegrid-next-free-slot events 540 1440 15) 600))))

(ert-deftest org-timegrid-test-next-free-slot-boundaries ()
  (let ((events (list (org-timegrid-event-create :start 590 :end 660)
                      (org-timegrid-event-create :start 540 :end 600)
                      (org-timegrid-event-create :start 0 :end 1440
                                                 :all-day t))))
    (should (= (org-timegrid-next-free-slot events 570 690 30) 660))
    (should-not (org-timegrid-next-free-slot events 570 689 30))
    (should (= (org-timegrid-next-free-slot events 700 730 30) 700))))

(ert-deftest org-timegrid-test-clock-formats ()
  ;; Minutes since midnight, full 24h time, full 12h time, 12h grid label.
  (cl-loop for (minute clock-24 clock-12 hour-12) in
           '((0    "00:00" "12:00 AM" "12 AM")
             (65   "01:05" "1:05 AM"  "1 AM")
             (720  "12:00" "12:00 PM" "12 PM")
             (905  "15:05" "3:05 PM"  "3 PM")
             (1439 "23:59" "11:59 PM" "11 PM")
             (1440 "00:00" "12:00 AM" "12 AM"))
           do
           (let ((org-timegrid-time-format '24h))
             (should (equal (org-timegrid--format-minute minute) clock-24)))
           (let ((org-timegrid-time-format '12h))
             (should (equal (org-timegrid--format-minute minute) clock-12))
             (should (equal (org-timegrid--format-minute minute 'hour) hour-12)))))

(ert-deftest org-timegrid-test-compact-block-ranges ()
  ;; Start/end minutes, expected 12h range, expected 24h range.
  (cl-loop for (start end range-12 range-24) in
           '((1020 1050 "5 – 5:30PM"       "17:00–17:30")
             (675  795  "11:15AM – 1:15PM" "11:15–13:15")
             (540  600  "9 – 10AM"         "09:00–10:00")
             (720  750  "12 – 12:30PM"     "12:00–12:30")
             (0    30   "12 – 12:30AM"     "00:00–00:30")
             (1380 1440 "11PM – 12AM (+1)" "23:00–00:00 (+1)")
             (1380 1500 "11PM – 1AM (+1)"  "23:00–01:00 (+1)"))
           do
           (let ((org-timegrid-time-format '12h))
             (should (equal (org-timegrid--format-range start end) range-12)))
           (let ((org-timegrid-time-format '24h))
             (should (equal (org-timegrid--format-range start end) range-24)))))

(ert-deftest org-timegrid-test-copy-midnight-observes-time-format ()
  (cl-loop for (org-timegrid-time-format expected) in
           '((12h "11:50 PM–12:00 AM  Night")
             (24h "23:50–24:00  Night"))
           do (should (equal (org-timegrid--format-copy-item "Night" 1430 1440)
                             expected))))

(ert-deftest org-timegrid-test-creation-previews-use-default-color ()
  (let ((org-timegrid-default-color 'red))
    (dolist (proposal (list (org-timegrid--proposal
                            '(:day 0 :minute 600) '(:day 0 :minute 660) nil)
                           (org-timegrid--all-day-create-proposal
                            '(:day 0) '(:day 1))))
      (let ((block (org-timegrid--operation-block proposal)))
        (should (equal (org-timegrid--accent block nil)
                       (org-timegrid--resolve-color 'red nil)))))))

(ert-deftest org-timegrid-test-current-time-pill-omits-period ()
  (cl-loop for (org-timegrid-time-format minute expected) in
           '((12h 0   "12:00")
             (12h 720 "12:00")
             (12h 905 "3:05")
             (24h 905 "15:05"))
           do
           (let ((svg (svg-create 200 2000)))
             (org-timegrid--draw-current-time
              svg 200 2000 146 (org-timegrid--palette) "sans-serif" 0 1 minute 0)
             (should (equal (dom-texts (car (dom-by-tag svg 'text))) expected)))))

(ert-deftest org-timegrid-test-hour-labels ()
  (cl-loop for (org-timegrid-time-format minute expected) in
           '((24h 0    ("00:00"))
             (24h 1380 ("23:00"))
             (12h 0    ("12" "AM"))
             (12h 720  ("12" "PM"))
             (12h 1380 ("11" "PM")))
           do
           (let ((svg (org-timegrid-svg-render
                       (org-timegrid-scene-day
                        nil minute (+ minute 60) 200 nil
                        (org-timegrid--capture-context)))))
             (should (equal (mapcar #'dom-texts (dom-by-tag svg 'text))
                            expected)))))

(ert-deftest org-timegrid-test-drag-and-keyboard-share-boundary-rules ()
  (let ((org-timegrid-days 7))
    (dolist (case '((all-day -2 0 14400 0 0 1 0 nil 1440)
                    (all-day 5 0 5760 5 0 6 0 nil 1440)
                    (all-day -2 0 7200 0 0 1 0 top 4320)
                    (all-day 5 0 5760 6 0 6 0 bottom -2880)
                    (timed 0 30 90 0 30 0 0 top -30)
                    (timed 6 1380 1440 6 1425 6 1430 bottom 5)))
      (pcase-let* ((`(,kind ,day ,start ,end ,from-day ,from-minute
                           ,to-day ,to-minute ,edge ,delta) case)
                   (source (org-timegrid--make-block
                            'event day start end "Event" nil nil kind))
                   (org-timegrid--state
                    (org-timegrid--calendar-state-create :blocks (list source)))
                   (surface (if (eq kind 'all-day) 'rail 'grid))
                   (drag (org-timegrid--proposal
                          (list :surface surface :block-id 'event
                                :day from-day :minute from-minute :edge edge)
                          (list :surface surface :day to-day :minute to-minute) nil))
                   (key (org-timegrid--edit-proposal source delta 0 edge)))
        (should (equal (org-timegrid--operation-block drag)
                       (org-timegrid--operation-block key)))))))

(ert-deftest org-timegrid-test-narrow-window-clicks-match-rendered-columns ()
  (with-temp-buffer
    (let* ((org-timegrid-days 7)
           (org-timegrid--state
            (org-timegrid--calendar-state-create
             :week-start 739900
             :blocks (cl-loop for day below 7 collect
                              (org-timegrid--make-block day day 600 660 "Event")))))
      (cl-letf (((symbol-function 'org-timegrid--window-width) (lambda () 420)))
        (org-timegrid-test--render-static)
        (dolist (geometry org-timegrid--geometry)
          (let ((xy (cons (+ (plist-get geometry :x) 5)
                          (+ (plist-get geometry :y) 5))))
            (when (< (car xy) 420)
              (cl-letf (((symbol-function 'org-timegrid--position-image-xy)
                         (lambda (_) xy)))
                (should (= (plist-get geometry :day)
                           (plist-get (org-timegrid--target nil) :day)))))))))))

(ert-deftest org-timegrid-test-reload-clears-only-missing-selection ()
  (with-temp-buffer
    (make-local-variable 'org-timegrid--state)
    (let* ((event (org-timegrid-event-create
                   :id 'event :title "Event" :start 144600 :end 144660))
           (events (list event))
           (org-timegrid--backend
            (org-timegrid-backend-create :list-function (lambda (&rest _) events)))
           (org-timegrid--state (org-timegrid--load-state 100)))
      (org-timegrid--ensure-cursor)
      (setf (org-timegrid--calendar-state-selected-id org-timegrid--state) 'event
            (org-timegrid--calendar-state-cursor-visible org-timegrid--state) t)
      (org-timegrid--reload-state 100)
      (should (eq (org-timegrid--selected-id) 'event))
      (setq events nil)
      (org-timegrid--reload-state 100)
      (should-not (org-timegrid--selected-id))
      (should (org-timegrid--cursor-visible-p)))))

(ert-deftest org-timegrid-test-empty-calendar-commands-handle-unset-cursor ()
  (let ((org-timegrid--state
         (org-timegrid--calendar-state-create :week-start 739900)))
    (should-not (org-timegrid--block-at-cursor))
    (should-error (org-timegrid--logical-selection) :type 'user-error)
    (cl-letf (((symbol-function 'org-timegrid--target) (lambda (_) nil)))
      (org-timegrid-visit '(double-mouse-1 nil)))))

(ert-deftest org-timegrid-test-layout-reuse-and-invalidation ()
  (with-temp-buffer
    (let* ((timed (org-timegrid--make-block 'timed 0 600 660 "Timed"))
           (all-day (org-timegrid--make-block 'all-day 0 0 1440 "All-day" nil nil 'all-day))
           (org-timegrid--state
            (org-timegrid--calendar-state-create :blocks (list timed all-day)))
           (rail-layout (org-timegrid--all-day-layout)))
      (org-timegrid--set-cursor 0 600)
      (should (eq rail-layout (org-timegrid--all-day-layout)))
      (setf (org-timegrid--calendar-state-preview org-timegrid--state)
            (org-timegrid--edit-proposal timed 15 0 nil))
      (should (seq-some (lambda (block)
                          (and (org-timegrid-block-preview block)
                               (= 615 (org-timegrid-block-start block))))
                        (org-timegrid--timed-layout)))
      (setf (org-timegrid--calendar-state-preview org-timegrid--state) nil
            (org-timegrid--calendar-state-blocks org-timegrid--state)
            (list (org-timegrid--make-block 'all-day 2 0 1440 "Changed" nil nil 'all-day)))
      (should-not (org-timegrid--timed-layout))
      (should (= 2880 (org-timegrid-block-rail-start
                       (car (org-timegrid--all-day-layout))))))))

(ert-deftest org-timegrid-test-isearch-caches-empty-horizon ()
  (with-temp-buffer
    (let* ((calls 0)
           (org-timegrid--state (org-timegrid--calendar-state-create :week-start 100))
           (org-timegrid--backend
            (org-timegrid-backend-create
             :list-function (lambda (&rest _) (cl-incf calls) nil))))
      (dotimes (_ 3) (should-not (org-timegrid-isearch--events)))
      (should (= 1 calls)))))

(ert-deftest org-timegrid-test-isearch-reload-preserves-custom-bindings ()
  (should (eq (keymap-lookup org-timegrid-mode-map "C-s")
              #'org-timegrid-isearch-forward))
  (should (eq (keymap-lookup org-timegrid-mode-map "C-r")
              #'org-timegrid-isearch-backward))
  (let ((org-timegrid-mode-map (copy-keymap org-timegrid-mode-map)))
    (keymap-set org-timegrid-mode-map "C-s" #'ignore)
    (keymap-set org-timegrid-mode-map "C-r" #'ignore)
    (load (expand-file-name "org-timegrid-isearch.el") nil t t)
    (should (eq (keymap-lookup org-timegrid-mode-map "C-s") #'ignore))
    (should (eq (keymap-lookup org-timegrid-mode-map "C-r") #'ignore))))

(ert-deftest org-timegrid-test-keyboard-move-snaps-off-grid-start ()
  (let* ((block (org-timegrid--make-block 1 3 993 1023 "test"))
         (first (org-timegrid--operation-block
                 (org-timegrid--edit-proposal block -15 0 nil)))
         (second (org-timegrid--operation-block
                  (org-timegrid--edit-proposal first -15 0 nil)))
         (day (org-timegrid--operation-block
               (org-timegrid--edit-proposal block 0 1 nil))))
    (should (equal (list (org-timegrid-block-start first)
                         (org-timegrid-block-end first))
                   '(975 1005)))
    (should (= (org-timegrid-block-start second) 960))
    (should (= (org-timegrid-block-start day) 993))))

(ert-deftest org-timegrid-test-keyboard-resize-snaps-edited-edge ()
  (let ((org-timegrid-slot-minutes 15))
    (pcase-dolist (`(,edge ,delta ,end ,range)
                   '((top -15 1038 (990 1038))
                     (top 15 1038 (1005 1038))
                     (bottom -15 1038 (993 1035))
                     (bottom 15 1038 (993 1050))
                     (bottom 30 1038 (993 1065))
                     (top 60 1038 (1020 1038))
                     (bottom -60 1038 (993 1020))
                     (top 15 1008 (993 1008))
                     (bottom -15 1008 (993 1008))))
      (let* ((block (org-timegrid--make-block 1 3 993 end "Event"))
             (resized (org-timegrid--operation-block
                       (org-timegrid--edit-proposal block delta 0 edge))))
        (should (equal range (list (org-timegrid-block-start resized)
                                  (org-timegrid-block-end resized))))))))

(defun org-timegrid-test--svg-image-spec (svg &rest properties)
  "Return an image spec for SVG without invoking an image backend."
  (append (list 'image :type 'svg :data
                (with-temp-buffer
                  (svg-print svg)
                  (buffer-string)))
          properties))

(defmacro org-timegrid-test--with-svg-data (&rest body)
  "Run BODY with real SVG support or an XML-only image substitute."
  (declare (indent 0) (debug t))
  `(if (image-type-available-p 'svg)
       (progn ,@body)
     (cl-letf (((symbol-function 'svg-image)
                #'org-timegrid-test--svg-image-spec))
       ,@body)))

(ert-deftest org-timegrid-test-org-default-filter ()
  (with-temp-buffer
    (org-mode)
    (insert "* DONE Hidden :private:\n:PROPERTIES:\n:CALENDAR: no\n:END:\n<2026-09-05 Sat 10:00 +1w>\n")
    (let* ((org-timegrid-org-show-done t)
           (org-timegrid-org-show-repeaters t)
           (org-timegrid-org-exclude-tags nil)
           (tree (org-element-parse-buffer))
           (headline (org-element-map tree 'headline #'identity nil t))
           (timestamp (org-element-map headline 'timestamp #'identity nil t)))
      (should (org-timegrid-org-default-filter headline timestamp))
      (let ((org-timegrid-org-show-done nil))
        (should-not (org-timegrid-org-default-filter headline timestamp)))
      (let ((org-timegrid-org-show-repeaters nil))
        (should-not (org-timegrid-org-default-filter headline timestamp)))
      (let ((org-timegrid-org-exclude-tags '("private")))
        (should-not (org-timegrid-org-default-filter headline timestamp))))))

(ert-deftest org-timegrid-tags-inheritance-and-color-order ()
  (with-temp-buffer
    (insert "#+FILETAGS: :file:\n* Parent :work:\n** Child :personal:urgent:unmapped:\n<2026-11-11 Wed 10:00-11:00>\n")
    (org-mode)
    (let ((org-timegrid-org-tag-color-alist
           '(("file" . green) ("work" . blue) ("personal" . red) ("urgent" . orange))))
      (dolist (case '((t nil ("file" "work" "personal" "urgent" "unmapped") orange)
                      (nil nil ("personal" "urgent" "unmapped") orange)
                      (("work") nil ("work" "personal" "urgent" "unmapped") orange)
                      ("work" nil ("work" "personal" "urgent" "unmapped") orange)
                      (t ("work") ("file" "personal" "urgent" "unmapped") orange)))
        (let* ((org-use-tag-inheritance (nth 0 case))
               (org-tags-exclude-from-inheritance (nth 1 case))
               (event (car (org-timegrid-org--buffer-events "tags.org"))))
          (should (equal (org-timegrid-event-tags event) (nth 2 case)))
          (should (eq (org-timegrid-event-color event) (nth 3 case))))))
    ;; Without mapped local tags, the nearest mapped ancestor wins.
    (let ((org-use-tag-inheritance t)
          (org-tags-exclude-from-inheritance nil))
      (dolist (mapping '((("file" . green) ("work" . blue))
                         (("file" . green))
                         nil))
        (let ((org-timegrid-org-tag-color-alist mapping))
          (should (eq (org-timegrid-event-color
                       (car (org-timegrid-org--buffer-events "tags.org")))
                      (cond ((assoc "work" mapping) 'blue)
                            ((assoc "file" mapping) 'green)))))))))

(ert-deftest org-timegrid-tags-exclusions-follow-inheritance ()
  (with-temp-buffer
    (insert "* Parent :private:\n** Child\n<2026-11-11 Wed 10:00-11:00>\n")
    (org-mode)
    (let ((org-timegrid-org-exclude-tags '("private"))
          (org-use-tag-inheritance t)
          (org-tags-exclude-from-inheritance nil))
      (should-not (org-timegrid-org--buffer-events "tags.org"))
      (let ((org-use-tag-inheritance nil))
        (should (= 1 (length (org-timegrid-org--buffer-events "tags.org")))))
      (let ((org-tags-exclude-from-inheritance '("private")))
        (should (= 1 (length (org-timegrid-org--buffer-events "tags.org")))))
      (let ((org-timegrid-org-filter-function (lambda (_headline _timestamp) t)))
        (should (= 1 (length (org-timegrid-org--buffer-events "tags.org"))))))))

(ert-deftest org-timegrid-tags-resolved-once-per-heading ()
  (dolist (tags '(" :work:" ""))
    (with-temp-buffer
      (insert "* Heading" tags "\n<2026-11-11 Wed 10:00-11:00>\n<2026-11-11 Wed 12:00-13:00>\n")
      (org-mode)
      (let ((original (symbol-function 'org-get-tags))
            (calls 0))
        (cl-letf (((symbol-function 'org-get-tags)
                   (lambda (&rest args)
                     (cl-incf calls)
                     (apply original args))))
          (should (= 2 (length (org-timegrid-org--buffer-events "tags.org"))))
          (should (= calls 1)))))))

(ert-deftest org-timegrid-tags-force-refresh-rereads-settings ()
  (with-temp-buffer
    (insert "* Parent :work:\n** Child\n<2026-11-11 Wed 10:00-11:00>\n")
    (org-mode)
    (let* ((org-use-tag-inheritance t)
           (org-tags-exclude-from-inheritance nil)
           (org-timegrid-org-tag-color-alist '(("work" . blue)))
           (org-timegrid-query-options nil)
           (start (org-timegrid-org--timestamp-minutes
                   (org-element-map (org-element-parse-buffer) 'timestamp
                     #'identity nil t) nil)))
      (should (eq 'blue (org-timegrid-event-color
                         (car (org-timegrid-org--cached-events "tags.org" start (+ start 60))))))
      (let ((org-use-tag-inheritance nil)
            (org-timegrid-query-options '(:force t)))
        (should-not (org-timegrid-event-color
                     (car (org-timegrid-org--cached-events "tags.org" start (+ start 60)))))))))

(ert-deftest org-timegrid-test-org-custom-filter-keeps-time-gate ()
  (with-temp-buffer
    (org-mode)
    (insert "* Keep\n<2026-09-05 Sat 10:00>\n* Reject\n<2026-09-05 Sat 11:00>\n* Inactive\n[2026-09-05 Sat 12:00]\n")
    (let ((org-timegrid-org-filter-function
           (lambda (headline _timestamp)
             (equal (org-element-property :raw-value headline) "Keep"))))
      (should (equal (mapcar #'org-timegrid-event-title
                             (org-timegrid-org--buffer-events "test.org"))
                     '("Keep"))))))

(ert-deftest org-timegrid-test-svg-colors-are-normalized ()
  (dolist (case '(("Red1" nil "#ff0000")
                  ("#abc" nil "#aabbcc")
                  ("not-a-color" "#3a5fcd" "#3a5fcd")))
    (pcase-let ((`(,color ,fallback ,expected) case))
      (ert-info ((format "color %s" color))
        (should (equal (org-timegrid--normalize-color color fallback) expected))))))

(ert-deftest org-timegrid-test-android-text-uses-paths ()
  (require 'org-timegrid-android)
  (unwind-protect
      (let ((svg (svg-create 100 20)))
        (org-timegrid-android--draw-text
         svg "Test 12" :x 2 :y 12 :font-size 10 :fill "#123456")
        (let ((xml (with-temp-buffer
                     (svg-print svg)
                     (buffer-string))))
          (should (string-match-p "<path" xml))
          (should (string-match-p "fill=\"#123456\"" xml))
          (should-not (string-match-p "<text" xml)))
        (let ((regular (svg-create 20 20))
              (medium (svg-create 20 20)))
          (org-timegrid-android--draw-text regular "A" :font-weight 400)
          (org-timegrid-android--draw-text medium "A" :font-weight 500)
          (should-not
           (equal (with-temp-buffer (svg-print regular) (buffer-string))
                  (with-temp-buffer (svg-print medium) (buffer-string))))))
    (advice-remove 'org-timegrid--draw-text
                   #'org-timegrid-android--draw-text)))

(ert-deftest org-timegrid-test-android-touch-scroll-uses-pixel-delta ()
  (require 'org-timegrid-android)
  (let ((org-timegrid-android-scroll-scale 0.5)
        seen)
    (with-current-buffer (window-buffer (selected-window))
      (setq-local org-timegrid--scroll-boundary '(bottom . 1.0)))
    (cl-letf (((symbol-function 'org-timegrid-scroll)
               (lambda (pixels window) (setq seen (list pixels window)))))
      (org-timegrid-android-scroll
       (list 'touchscreen-scroll (selected-window) 4 37))
      (should (equal seen (list 18.5 (selected-window))))
      (org-timegrid-android-scroll
       (list 'touchscreen-scroll (selected-window) 4 200))
      (should (equal seen (list 48 (selected-window))))
      (should-not
       (buffer-local-value 'org-timegrid--scroll-boundary
                           (window-buffer (selected-window)))))))

(ert-deftest org-timegrid-test-android-configures-shared-one-day-view ()
  (require 'org-timegrid-android)
  (with-temp-buffer
    (org-timegrid-mode)
    (org-timegrid-android--configure-buffer)
    (should (zerop echo-keystrokes))
    (should (= org-timegrid-days 1))
    (should (= org-timegrid-default-zoom org-timegrid-android-zoom))
    (should-not touch-screen-display-keyboard)
    (should (equal org-timegrid-header-title-style
                   org-timegrid-android-header-title-style))
    (should (equal org-timegrid-single-day-label-style
                   org-timegrid-android-single-day-label-style))
    (let ((org-timegrid-android-display-keyboard t))
      (org-timegrid-android--configure-buffer)
      (should touch-screen-display-keyboard)
      (should-not touch-screen-keyboard-function))))

(ert-deftest org-timegrid-test-face-color-is-svg-safe ()
  (cl-letf (((symbol-function 'face-attribute)
             (lambda (&rest _ignored) "Red1")))
    (should (equal (org-timegrid--face-color 'error :foreground "#d94b4b")
                   "#ff0000"))))

(ert-deftest org-timegrid-test-font-size-uses-resolved-pixels ()
  (with-temp-buffer
    (let ((org-timegrid-default-zoom 1.0))
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                ((symbol-function 'face-attribute)
                 (lambda (_face attribute &rest _)
                   (pcase attribute
                     (:font (font-spec :family "Monospace" :size 0))
                     (:height 140))))
                ((symbol-function 'face-font)
                 (lambda (face frame)
                   (should (eq face 'default))
                   (should-not frame)
                   "resolved-font"))
                ((symbol-function 'font-info)
                 (lambda (name frame)
                   (should (equal name "resolved-font"))
                   (should-not frame)
                   ["resolved-font" "resolved-font" 19 24]))
                ((symbol-function 'frame-char-height) (lambda (&optional _) 24))
                ((symbol-function 'org-timegrid--default-font-height)
                 (lambda (&optional _) 48)))
        (should (= (org-timegrid--frame-font-size) 19))
        (should (= (org-timegrid--default-font-size) 38))))))

(ert-deftest org-timegrid-test-terminal-font-size-uses-reference ()
  (with-temp-buffer
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) nil))
              ((symbol-function 'font-info)
               (lambda (&rest _) (ert-fail "Terminal has no pixel font"))))
      (should (= (org-timegrid--frame-font-size)
                 org-timegrid--reference-font-size)))))

(ert-deftest org-timegrid-test-text-scale-controls-svg-scale ()
  (with-temp-buffer
    (let ((org-timegrid-default-zoom 1.0))
      (cl-letf (((symbol-function 'org-timegrid--default-font-height)
                 (lambda (&optional _window) 36))
                ((symbol-function 'org-timegrid--frame-font-factor)
                 (lambda (&optional _window) 1))
                ((symbol-function 'org-timegrid--default-font-size)
                 (lambda (&optional _window) 20)))
        (should (= (org-timegrid--zoom-factor) 2))
        (should (= (org-timegrid--pixels-per-minute) 1.8))
        (should (= (org-timegrid--font-size 10) 20))
        (should (= (org-timegrid--grid-top-inset) 12))
        (should (= (org-timegrid--header-title-height) 44))
        (should (= (org-timegrid--rail-top) 74))))))

(ert-deftest org-timegrid-test-text-scale-keeps-svg-width-fixed ()
  (with-temp-buffer
    (let ((org-timegrid-days 7)
          (org-timegrid-default-zoom 1.0))
      (cl-letf (((symbol-function 'org-timegrid--window-width)
                 (lambda () 700))
                ((symbol-function 'org-timegrid--default-font-size)
                 (lambda (&optional _window) 40)))
        (let ((rectangle
               (progn
                 (setq-local org-timegrid--state
                             (org-timegrid--calendar-state-create
                              :week-start 100
                              :cursor (org-timegrid--cursor-state-create
                                       :surface 'grid :day 0 :minute 60)
                              :cursor-visible t))
                 (org-timegrid--cursor-rectangle))))
          (should (= (plist-get rectangle :x)
                     (1+ (* org-timegrid--label-width 4))))
          (should (= (plist-get rectangle :width)
                     (- (/ (- 700 (* org-timegrid--label-width 4)
                              (org-timegrid--clock-edge-padding)) 7.0) 2)))
          (should (= (plist-get rectangle :height)
                     (* org-timegrid-slot-minutes
                        0.9 4))))))))

(ert-deftest org-timegrid-test-label-gutter-has-frame-font-minimum ()
  (with-temp-buffer
    (cl-letf (((symbol-function 'org-timegrid--zoom-factor)
               (lambda (&optional _window) 0.5))
              ((symbol-function 'org-timegrid--frame-font-factor)
               (lambda (&optional _window) 1)))
      (should (= (org-timegrid--label-width)
                 org-timegrid--label-width)))))

(ert-deftest org-timegrid-test-fixed-header-factor-ignores-calendar-zoom ()
  (let ((org-timegrid-default-zoom 3))
    (cl-letf (((symbol-function 'frame-char-height)
               (lambda (&optional _frame) org-timegrid--reference-font-height))
              ((symbol-function 'org-timegrid--default-font-height)
               (lambda (&optional _window) 72)))
      (should (= (org-timegrid--frame-font-factor) 1)))))

(ert-deftest org-timegrid-test-agenda-strip-uses-timegrid-scale ()
  (with-temp-buffer
    (org-timegrid-test--with-svg-data
      (cl-letf (((symbol-function 'org-timegrid--zoom-factor)
                 (lambda (&optional _window) 2))
                ((symbol-function 'org-timegrid--frame-font-factor)
                 (lambda (&optional _window) 1)))
        (let ((data (plist-get (cdr (org-timegrid-day-image nil 0 60 400))
                               :data)))
          (should (string-match-p "height=\"120\"" data))
          (should (string-match-p "font-size=\"20\"" data)))))))

(ert-deftest org-timegrid-test-agenda-strip-labels-unaligned-window ()
  (with-temp-buffer
    (org-timegrid-test--with-svg-data
      (let ((data (plist-get (cdr (org-timegrid-day-image nil 557 617 400))
                             :data)))
        (should (string-match-p ">[[:space:]]*10</text>" data))))))

(ert-deftest org-timegrid-test-agenda-strip-follows-agenda-day ()
  (let ((org-starting-day 12345))
    (should (= (org-timegrid-agenda--display-day) 12345))
    (cl-letf (((symbol-function 'org-timegrid-week)
               (lambda (day) day)))
      (should (= (org-timegrid-agenda-open-week) 12345)))))

(ert-deftest org-timegrid-test-plain-c-x-plus-zooms-calendar ()
  (should (eq (lookup-key org-timegrid-mode-map (kbd "C-x +"))
              #'text-scale-adjust)))

(ert-deftest org-timegrid-test-precision-scroll-uses-calendar-pixels ()
  (let (scrolled)
    (cl-letf (((symbol-function 'org-timegrid--event-window)
               (lambda (_event) 'calendar-window))
              ((symbol-function 'org-timegrid-scroll)
               (lambda (pixels window) (setq scrolled (list pixels window)))))
      (org-timegrid-precision-scroll
       '(wheel-up nil nil nil (0.0 . 7.5)))
      (should (equal scrolled '(-7.5 calendar-window))))))

(ert-deftest org-timegrid-test-align-now-clamps-to-calendar-edges ()
  (with-temp-buffer
    (let ((org-timegrid-start-hour 0)
          (org-timegrid--image-height 1500)
          scrolled)
      (cl-letf (((symbol-function 'org-timegrid--grid-top-inset)
                 (lambda () 10))
                ((symbol-function 'org-timegrid--pixels-per-minute)
                 (lambda () 1))
                ((symbol-function 'window-body-height)
                 (lambda (_window &optional _pixelwise) 600))
                ((symbol-function 'org-timegrid--set-vscroll)
                 (lambda (_window pixels) (setq scrolled pixels))))
        (dolist (case '((720 730) (1410 900) (0 10)))
          (pcase-let ((`(,minute ,expected) case))
            (cl-letf (((symbol-function 'org-timegrid--now-minute)
                       (lambda () minute)))
              (org-timegrid--align-now 'calendar-window)
              (should (= scrolled expected)))))
        ;; Zoom anchors remain centered.
        (org-timegrid--align-minute 'calendar-window 720)
        (should (= scrolled 430))))))

(ert-deftest org-timegrid-test-goto-today-avoids-rebuilding-current-range ()
  (with-temp-buffer
    (let* ((today (calendar-absolute-from-gregorian (calendar-current-date)))
           (range (org-timegrid--range-start today))
           (org-timegrid--state
            (org-timegrid--calendar-state-create :week-start range))
           rebuilt)
      (cl-letf (((symbol-function 'org-timegrid--reload-state)
                 (lambda (&rest _) (setq rebuilt t)))
                ((symbol-function 'org-timegrid--refresh)
                 (lambda (&rest _) (setq rebuilt t))))
        (org-timegrid-goto-today)
        (should-not rebuilt)))))

(ert-deftest org-timegrid-test-goto-today-reload-aligns-now-at-top ()
  (with-temp-buffer
    (let* ((today (calendar-absolute-from-gregorian (calendar-current-date)))
           (range (org-timegrid--range-start today))
           (org-timegrid--state
            (org-timegrid--calendar-state-create :week-start range))
           reloaded refreshed)
      (cl-letf (((symbol-function 'org-timegrid--reload-state)
                 (lambda (start) (setq reloaded start)))
                ((symbol-function 'org-timegrid--now-minute)
                 (lambda () 1020))
                ((symbol-function 'org-timegrid--refresh)
                 (lambda (&optional preserve minute alignment)
                   (setq refreshed (list preserve minute alignment)))))
        (org-timegrid-goto-today t)
        (should (= reloaded range))
        (should (equal refreshed '(nil 1020 top)))))))

(ert-deftest org-timegrid-test-date-navigation-preserves-scroll ()
  (with-temp-buffer
    (let* ((org-timegrid-days 7)
           (range 700000)
           (org-timegrid--state
            (org-timegrid--calendar-state-create :week-start range))
           (org-timegrid--backend
            (org-timegrid-backend-create :list-function (lambda (&rest _) nil)))
           refreshed)
      (cl-letf (((symbol-function 'org-timegrid--refresh)
                 (lambda (&optional preserve &rest _) (setq refreshed preserve)))
                ((symbol-function 'org-timegrid--schedule-prewarm) #'ignore))
        (dolist (navigation '((org-timegrid-backward-day . -1)
                              (org-timegrid-forward-day . 1)
                              (org-timegrid-previous-week . -7)
                              (org-timegrid-next-week . 7)))
          (setq refreshed nil)
          (funcall (car navigation))
          (cl-incf range (cdr navigation))
          (should (= range (org-timegrid--calendar-state-week-start org-timegrid--state)))
          (should refreshed))))))

(ert-deftest org-timegrid-test-date-navigation-moves-cursor-highlight ()
  (with-temp-buffer
    (let ((org-timegrid-days 7)
          (range 700000))
      (cl-letf (((symbol-function 'org-timegrid--load-state)
                 (lambda (start)
                   (org-timegrid--calendar-state-create
                    :week-start start
                    :blocks (list (org-timegrid-block-create
                                   :id 'event :day (- (+ range 2) start)
                                   :start 840 :end 900)))))
                ((symbol-function 'org-timegrid--refresh) #'ignore)
                ((symbol-function 'org-timegrid--schedule-prewarm) #'ignore))
        (setq-local org-timegrid--state (org-timegrid--load-state range))
        (org-timegrid--set-cursor 2 840)
        (setf (org-timegrid--calendar-state-cursor-visible org-timegrid--state) t)
        (should (eq (org-timegrid--selected-id) 'event))
        (org-timegrid-forward-day)
        (should (= (org-timegrid--cursor-calendar-minute)
                   (+ (* (+ range 3) 1440) 840)))
        (should (org-timegrid--cursor-visible-p))
        (should (org-timegrid--block 'event))
        (should-not (org-timegrid--selected-id))
        (org-timegrid-backward-day)
        (should (eq (org-timegrid--selected-id) 'event))))))

(ert-deftest org-timegrid-test-refresh-preserves-displayed-range-and-scroll ()
  (with-temp-buffer
    (let* ((range 700000)
           (org-timegrid--state
            (org-timegrid--calendar-state-create :week-start range))
           reloaded refreshed
           (org-timegrid--backend
            (org-timegrid-backend-create
             :list-function (lambda (start _end) (setq reloaded start) nil))))
      (cl-letf (((symbol-function 'org-timegrid--refresh)
                 (lambda (&optional preserve minute alignment)
                   (setq refreshed (list preserve minute alignment)))))
        (org-timegrid-refresh)
        (should (= reloaded (* range 1440)))
        (should (= (org-timegrid--calendar-state-week-start org-timegrid--state) range))
        (should (equal refreshed '(t nil nil)))))))

(ert-deftest org-timegrid-test-scroll-boundary-distinguishes-rebound-from-reversal ()
  (with-temp-buffer
    (org-timegrid-mode)
    (setq-local org-timegrid--image-height 1000
                org-timegrid--scroll-boundary '(top . 10.0))
    (let (scrolled now)
      (cl-letf (((symbol-function 'window-live-p) (lambda (_window) t))
                ((symbol-function 'window-buffer)
                 (lambda (_window) (current-buffer)))
                ((symbol-function 'window-body-height)
                 (lambda (&rest _ignored) 500))
                ((symbol-function 'org-timegrid--window-scroll-pixels)
                 (lambda (_window) 0))
                ((symbol-function 'org-timegrid--set-vscroll)
                 (lambda (_window pixels) (setq scrolled pixels)))
                ((symbol-function 'float-time) (lambda (&optional _time) now)))
        (dolist (case '((10.2 nil rebound) (10.4 90 deliberate-reversal)))
          (pcase-let ((`(,time ,expected ,name) case))
            (ert-info (name)
              (setq now time scrolled nil
                    org-timegrid--scroll-boundary '(top . 10.0))
              (org-timegrid-scroll 90 'calendar-window)
              (should (equal scrolled expected)))))))))

(ert-deftest org-timegrid-test-precision-scroll-overrides-global-mode-locally ()
  (with-temp-buffer
    (setq-local minor-mode-overriding-map-alist
                '((pixel-scroll-precision-mode . old-map)))
    (org-timegrid--install-precision-scroll-override)
    (should (eq (lookup-key
                 (cdr (assq 'pixel-scroll-precision-mode
                            minor-mode-overriding-map-alist))
                 [remap pixel-scroll-precision])
                #'org-timegrid-precision-scroll))))

(ert-deftest org-timegrid-test-range-start-keeps-date-in-visible-range ()
  (let ((org-timegrid-days 3)
        (org-timegrid-range-alignment 'week)
        (calendar-week-start-day 0))
    (dolist (case '(((9 1 2026) (8 30 2026) week-start-visible)
                    ((9 2 2026) (8 31 2026) trailing-range)))
      (pcase-let ((`(,date ,expected ,name) case))
        (ert-info (name)
          (should (= (org-timegrid--range-start
                      (calendar-absolute-from-gregorian date))
                     (calendar-absolute-from-gregorian expected))))))))

(ert-deftest org-timegrid-test-range-start-centers-target-date ()
  (let ((org-timegrid-range-alignment 'center))
    (dolist (date '((1 1 2026) (3 1 2028) (9 27 2026)))
      (let ((absolute (calendar-absolute-from-gregorian date)))
        (cl-loop for org-timegrid-days from 1 to 7
                 for column in '(1 2 2 3 3 4 4)
                 do (should (= (org-timegrid--range-start absolute)
                               (- absolute (1- column)))))))
    (let ((org-timegrid-days 7))
      (should (= (org-timegrid--range-start)
                 (- (calendar-absolute-from-gregorian
                     (calendar-current-date)) 3))))))

(ert-deftest org-timegrid-test-load-state-honours-visible-day-count ()
  (let* ((org-timegrid-days 3)
         requested-start requested-end
         (org-timegrid--backend
          (org-timegrid-backend-create
           :name "test"
           :list-function
           (lambda (start end)
             (setq requested-start start
                   requested-end end)
             nil))))
    (org-timegrid--load-state 100)
    (should (= requested-start (* 100 1440)))
    (should (= requested-end (* 103 1440)))))

(ert-deftest org-timegrid-test-isearch-finds-nearest-adjacent-week ()
  (with-temp-buffer
    (let* ((org-timegrid-days 7)
           (org-timegrid-isearch-week-limit 2)
           (org-timegrid--state
            (org-timegrid--calendar-state-create :week-start 100))
           (events
            (list (org-timegrid-event-create
                   :id 'past :title "Needle past" :start (* 95 1440)
                   :end (+ (* 95 1440) 60))
                  (org-timegrid-event-create
                   :id 'near :title "Needle near" :start (* 108 1440)
                   :end (+ (* 108 1440) 60))
                  (org-timegrid-event-create
                   :id 'far :title "Needle far" :start (* 113 1440)
                   :end (+ (* 113 1440) 60))))
           (org-timegrid--backend
            (org-timegrid-backend-create
             :name "search" :list-function (lambda (_start _end) events)))
           (isearch-regexp nil)
           (isearch-regexp-function nil)
           (isearch-case-fold-search t))
      (let ((isearch-forward t))
        (should (eq (org-timegrid-event-id
                     (org-timegrid-isearch--matching-event "needle"))
                    'near)))
      (let ((isearch-forward nil))
        (should (eq (org-timegrid-event-id
                     (org-timegrid-isearch--matching-event "needle"))
                    'past))))))

(ert-deftest org-timegrid-test-isearch-index-follows-block-order ()
  (with-temp-buffer
    (insert " \n ")
    (let* ((org-timegrid--tile-count 2)
           (org-timegrid--tile-markers (vector 1 3))
           (first (org-timegrid-block-create :id 'first :title "First"))
           (second (org-timegrid-block-create :id 'second :title "Second")))
      (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) t))
                ((symbol-function 'org-timegrid--ordered-blocks)
                 (lambda () (list first second))))
        (org-timegrid-isearch--index))
      (should (< (caar (mapcar #'cdr org-timegrid-isearch--anchors))
                 (caadr (mapcar #'cdr org-timegrid-isearch--anchors))))
      (should (= (aref org-timegrid--tile-markers 1)
                 (+ 3 (length "First\0Second\0")))))))

(ert-deftest org-timegrid-test-isearch-sync-preserves-native-search-state ()
  (with-temp-buffer
    (insert (propertize "needle" 'org-timegrid-isearch-block 'block))
    (goto-char (point-max))
    (set-match-data (list (point-min) (point-max)))
    (let ((isearch-mode t)
          (isearch-success t)
          (isearch-string "needle")
          (followed 0)
          (point (point))
          (match-data (match-data t)))
      (cl-letf (((symbol-function 'org-timegrid--scroll-cursor-into-view)
                 (lambda () (cl-incf followed)))
                ((symbol-function 'org-timegrid--goto-block)
                 (lambda (_block)
                   (goto-char (point-min))
                   (string-match "other" "other"))))
        (org-timegrid-isearch--sync)
        (org-timegrid-isearch--sync))
      (should (= followed 2))
      (should (= (point) point))
      (should (equal (match-data t) match-data)))))

(ert-deftest org-timegrid-test-isearch-separates-display-and-search-point ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "needle\ncalendar tile")
      (goto-char 7)
      (set-match-data '(1 7))
      (let ((org-timegrid--saved-vscroll 600))
        (cl-letf (((symbol-function 'org-timegrid--set-vscroll)
                   (lambda (_window pixels)
                     (should (= pixels 600))
                     (goto-char (point-max)))))
          (dotimes (_ 2)
            (org-timegrid-isearch--display-point)
            (should (= (point) (point-max)))
            (should (= org-timegrid-isearch--search-point 7))
            (should (equal (match-data t) '(1 7)))
            (org-timegrid-isearch--restore-point)
            (should (= (point) 7))
            (should-not org-timegrid-isearch--search-point)))))))

(ert-deftest org-timegrid-test-isearch-abort-restores-selection ()
  (with-temp-buffer
    (insert " ")
    (let* ((cursor (org-timegrid--cursor-state-create
                    :surface 'grid :day 2 :minute 600 :lane 0))
           (org-timegrid--state
            (org-timegrid--calendar-state-create
             :week-start 100
             :cursor (org-timegrid--cursor-state-create
                      :surface 'rail :day 4 :minute 0 :lane 0)
             :cursor-visible t :selected-id 'search-match))
           (org-timegrid-isearch--origin
            (list 100 cursor t 'original-selection))
           (org-timegrid-isearch--point (point-min))
           (isearch-mode-end-hook-quit t))
      (cl-letf (((symbol-function 'org-timegrid--reload-state) #'ignore)
                ((symbol-function 'org-timegrid--refresh) #'ignore))
        (org-timegrid-isearch--finish))
      (should (eq (org-timegrid--calendar-state-selected-id
                   org-timegrid--state)
                  'original-selection))
      (should (equal (org-timegrid--cursor) cursor)))))

(ert-deftest org-timegrid-test-model-preserves-explicit-time-kinds ()
  (let* ((event (org-timegrid-event-create
                 :id 'date-only :title "Holiday" :start 14400 :end 15840
                 :all-day t))
         (block (org-timegrid-event-to-block event 10)))
    (should (org-timegrid-block-p block))
    (should (eq (org-timegrid-block-time-kind block) 'all-day)))
  (dolist (case '((timed 0 60 120 -120 0 0 60)
                  (all-day 0 0 2880 -1440 -1 0 2880)))
    (pcase-let ((`(,kind ,day ,start ,end ,delta
                          ,expected-day ,expected-start ,expected-end)
                 case))
      (ert-info ((symbol-name kind))
        (let* ((block (org-timegrid-block-create
                       :id kind :day day :start start :end end
                       :time-kind kind))
               (moved (org-timegrid--transform-block-range block delta nil)))
          (should (equal (list (org-timegrid-block-time-kind moved)
                               (org-timegrid-block-day moved)
                               (org-timegrid-block-start moved)
                               (org-timegrid-block-end moved))
                         (list kind expected-day expected-start expected-end))))))))

(ert-deftest org-timegrid-test-backend-supports-modern-and-legacy-contracts ()
  (let* ((event (org-timegrid-event-create
                 :id 'event :title "Event" :start 144000 :end 144030))
         (block (org-timegrid-block-create
                 :id 'event :day 0 :start 0 :end 30
                 :title "Event" :time-kind 'timed))
         (org-timegrid--state
          (org-timegrid--calendar-state-create :week-start 100)))
    (cl-letf (((symbol-function 'org-timegrid--refresh-data) #'ignore))
      (dolist (contract '(modern legacy))
        (ert-info ((symbol-name contract))
          (let ((created nil)
                (updated nil))
            (let ((org-timegrid--backend
                   (org-timegrid-backend-create
                    :name (symbol-name contract)
                    :list-function (lambda (_start _end) nil)
                    :create-function
                    (if (eq contract 'modern)
                        (lambda (_title _start _end
                                 &optional _source _target time-kind)
                          (setq created time-kind))
                      (lambda (_title _start _end _source)
                        (setq created t))))))
              (org-timegrid--backend-create "Event" block))
            (org-timegrid--call-update
             (if (eq contract 'modern)
                 (lambda (_event _start _end _title time-kind)
                   (setq updated time-kind))
               (lambda (_event _start _end) (setq updated t)))
             event 144015 144045 nil 'timed)
            (should (equal created (if (eq contract 'modern) 'timed t)))
            (should (equal updated (if (eq contract 'modern) 'timed t)))))))))

(ert-deftest org-timegrid-test-mixed-kind-render-smoke ()
  (let* ((org-timegrid-days 3)
         (week 100)
         (timed-event (org-timegrid-event-create
                       :id 'timed :title "Meeting"
                       :start (+ (* week 1440) 600)
                       :end (+ (* week 1440) 660)))
         (all-day-event (org-timegrid-event-create
                         :id 'all-day :title "Holiday"
                         :start (* week 1440) :end (* (1+ week) 1440)
                         :all-day t))
         (blocks (org-timegrid-events-to-blocks
                  (list timed-event all-day-event) week)))
    (with-temp-buffer
      (org-timegrid-mode)
      (setq-local org-timegrid--state
                  (org-timegrid--calendar-state-create
                   :week-start week
                   :events (list timed-event all-day-event)
                   :blocks blocks))
      (org-timegrid-test--with-svg-data
        (should (eq (car (org-timegrid-test--render-static)) 'svg))
        (should (stringp (org-timegrid--header))))
      (should (= (length (org-timegrid--timed-blocks)) 1))
      (should (= (length (org-timegrid--all-day-blocks)) 1)))))

(ert-deftest org-timegrid-test-org-preserves-kind-through-entry-lifecycle ()
  (with-temp-buffer
    (org-mode)
    (insert "* Event\n")
    (let* ((start (* 1440
                     (calendar-absolute-from-gregorian '(8 26 2026))))
           (marker (copy-marker (point-min))))
      ;; A full-day duration explicitly marked timed must not be inferred as
      ;; all-day merely from its endpoints.
      (org-timegrid-org--create-event
       "Event" start (+ start 1440) nil marker 'timed)
      (goto-char (point-min))
      (should (re-search-forward "00:00" nil t))
      (let ((event (car (org-timegrid-org--buffer-events "test.org"))))
        (should-not (org-timegrid-event-all-day event))
        (org-timegrid-org--update-event-range
         event start (+ start 1440) nil 'all-day)
        (goto-char (point-min))
        (should-not (re-search-forward "[0-9][0-9]:[0-9][0-9]" nil t))
        (let ((event (car (org-timegrid-org--buffer-events "test.org"))))
          (should (org-timegrid-event-all-day event))
          (org-timegrid-org--update-event-range
           event start (+ start 30) nil 'timed)
          (let ((event (car (org-timegrid-org--buffer-events "test.org"))))
            (should-not (org-timegrid-event-all-day event))
            (should (= (org-timegrid-event-start event) start))
            (should (= (org-timegrid-event-end event) (+ start 30)))))))))

(ert-deftest org-timegrid-test-drag-proposal-transition-matrix ()
  (let ((org-timegrid-default-duration-minutes 45)
        (cases
         '((timed-to-all-day
            (meeting 1 600 690 timed)
            (:surface grid :block-id meeting :day 1 :minute 615)
            (:surface rail :day 4 :minute 0)
            nil move (all-day 4 0 1440))
           (all-day-to-timed
            (holiday 2 0 1440 all-day)
            (:surface rail :block-id holiday :day 2 :minute 0)
            (:surface grid :day 5 :minute 780)
            nil move (timed 5 780 825))
           (multi-day-to-grid-rejected
            (trip 2 0 2880 all-day)
            (:surface rail :block-id trip :day 2 :minute 0)
            (:surface grid :day 5 :minute 780)
            nil nil error)
           (resize-all-day-start
            (trip 1 0 4320 all-day)
            (:surface rail :block-id trip :day 1 :minute 0 :edge top)
            (:surface rail :day 2 :minute 0)
            nil resize (all-day 2 0 2880))
           (resize-all-day-end
            (trip 1 0 4320 all-day)
            (:surface rail :block-id trip :day 1 :minute 0 :edge bottom)
            (:surface rail :day 5 :minute 0)
            nil resize (all-day 1 0 7200))
           (duplicate-entry
            (meeting 1 600 660 timed)
            (:surface grid :block-id meeting :day 1 :minute 615)
            (:surface grid :day 2 :minute 615)
            duplicate-entry duplicate-entry (timed 2 600 660))
           (add-occurrence
            (meeting 1 600 660 timed)
            (:surface grid :block-id meeting :day 1 :minute 615)
            (:surface grid :day 2 :minute 615)
            add-occurrence add-occurrence (timed 2 600 660)))))
    (dolist (case cases)
      (pcase-let* ((`(,name (,id ,day ,start ,end ,time-kind)
                              ,origin ,target ,requested-kind
                              ,expected-kind ,expected-block)
                    case)
                   (source (org-timegrid-block-create
                            :id id :day day :start start :end end
                            :title (symbol-name id) :time-kind time-kind))
                   (source-before (copy-org-timegrid-block source))
                   (org-timegrid--state
                    (org-timegrid--calendar-state-create
                     :week-start 100 :blocks (list source)))
                   (proposal (org-timegrid--proposal
                              origin target requested-kind))
                   (block (org-timegrid--operation-block proposal)))
        (ert-info ((symbol-name name))
          (should (eq (org-timegrid--operation-kind proposal) expected-kind))
          (if (eq expected-block 'error)
              (should (org-timegrid--operation-error proposal))
            (should-not (org-timegrid--operation-error proposal))
            (should
             (equal (list (org-timegrid-block-time-kind block)
                          (org-timegrid-block-day block)
                          (org-timegrid-block-start block)
                          (org-timegrid-block-end block))
                    expected-block)))
          ;; Constructing a hover preview must never mutate its source.
          (should (equal source source-before)))))))

(ert-deftest org-timegrid-test-mouse-input-routing-contract ()
  ;; Every image-map area must retain ownership of its logical surface while
  ;; a preview changes the pixels beneath the pointer.
  (dolist (case '((header-line t)
                  (calendar-rail-block t)
                  (calendar-rail-resize t)
                  (nil nil)
                  (calendar-block nil)
                  (calendar-resize nil)))
    (pcase-let ((`(,area ,railp) case))
      (ert-info ((format "area %s" area))
        (should (eq (and (org-timegrid--rail-area-p area) t) railp)))))
  ;; All-day resize edges are horizontal targets.
  (let ((org-timegrid--header-geometry
         '((:id trip :x 100 :y 50 :width 200 :height 18
                :allow-left t :allow-right t))))
    (let ((map (org-timegrid--header-image-map)))
      (should (= (length map) 3))
      (should (equal (plist-get (nth 2 (car map)) 'pointer) 'hdrag))
      (should (equal (plist-get (nth 2 (cadr map)) 'pointer) 'hdrag))))
  ;; A double press must never enter the drag tracker; its release visits.
  (dolist (case `((,org-timegrid-mode-map [down-mouse-1]
                   org-timegrid-press)
                  (,org-timegrid-mode-map [double-down-mouse-1]
                   org-timegrid-ignore-double-press)
                  (,org-timegrid-mode-map [double-mouse-1]
                   org-timegrid-visit)
                  (,org-timegrid-mode-map
                   [calendar-block double-down-mouse-1]
                   org-timegrid-ignore-double-press)
                  (,org-timegrid--header-map
                   [calendar-rail-block double-down-mouse-1]
                   org-timegrid-ignore-double-press)
                  (,org-timegrid--header-map
                   [calendar-rail-block double-mouse-1]
                   org-timegrid-header-visit)))
    (pcase-let ((`(,map ,event ,command) case))
      (ert-info ((format "event %s" event))
        (should (eq (lookup-key map event) command))))))

(ert-deftest org-timegrid-test-header-navigation-targets ()
  (let ((org-timegrid-days 1))
    (cl-letf (((symbol-function 'org-timegrid--header-left-offset) (lambda (_) 0)))
      (should (eq (org-timegrid--header-navigation-action
                   nil '(20 . 10) (selected-window))
                  #'org-timegrid-goto-date)))
    (cl-letf (((symbol-function 'org-timegrid--header-left-offset) (lambda (_) 0)))
      (should (eq (org-timegrid--header-navigation-action
                   nil (cons 1 (1+ (org-timegrid--header-title-height)))
                   (selected-window))
                  #'org-timegrid-goto-today)))))

(ert-deftest org-timegrid-test-cross-surface-preview-does-not-resize-drag-rail ()
  (let* ((source (org-timegrid-block-create
                  :id 'meeting :day 1 :start 600 :end 660
                  :title "Meeting" :time-kind 'timed))
         (org-timegrid--state
          (org-timegrid--calendar-state-create
           :week-start 100 :blocks (list source)))
         (org-timegrid--drag-rail-rows
          (org-timegrid--rail-row-count (org-timegrid--all-day-layout))))
    (should (= org-timegrid--drag-rail-rows 1))
    (setf (org-timegrid--calendar-state-preview org-timegrid--state)
          (org-timegrid--proposal
           '(:surface grid :block-id meeting :day 1 :minute 615)
           '(:surface rail :day 4 :minute 0) nil))
    ;; The preview now needs an event row plus the usual empty row, but the
    ;; active gesture retains the one-row coordinate system it began with.
    (should (= (org-timegrid--rail-row-count (org-timegrid--all-day-layout)) 2))
    (should (= org-timegrid--drag-rail-rows 1))))

(ert-deftest org-timegrid-test-yank-selects-entry-identity-semantics ()
  (let* ((source (org-timegrid-event-create
                  :id 'source :title "Meeting" :start 100 :end 160
                  :source 'source-record))
         (org-timegrid--state
          (org-timegrid--calendar-state-create
           :week-start 0
           :cursor (org-timegrid--cursor-state-create
                    :surface 'grid :day 2 :minute 600 :lane 0)
           :cursor-visible t))
         (kill-ring
          (list
           (propertize
            "Meeting" 'org-timegrid-payload
            (list :version 1 :cut nil
                  :items (list (list :title "Meeting" :offset 0 :duration 60
                                     :time-kind 'timed :event source
                                     :target 'source-record))))))
         targets)
    (cl-letf (((symbol-function 'org-timegrid--backend-create)
               (lambda (_title _block _source target) (push target targets)))
              ((symbol-function 'org-timegrid--transaction)
               (lambda (function) (funcall function)))
              ((symbol-function 'org-timegrid--reveal-cursor) #'ignore))
      (org-timegrid-yank)
      (org-timegrid-yank t)
      (let ((payload (get-text-property 0 'org-timegrid-payload
                                        (car kill-ring))))
        (put-text-property 0 (length (car kill-ring)) 'org-timegrid-payload
                           (plist-put payload :cut t) (car kill-ring)))
      (org-timegrid-yank))
    (should (equal (nreverse targets)
                   '(nil source-record source-record)))))

(ert-deftest org-timegrid-test-calendar-region-is-half-open-and-reversible ()
  (let ((org-timegrid--state
         (org-timegrid--calendar-state-create
          :week-start 100
          :cursor (org-timegrid--cursor-state-create
                   :surface 'grid :day 2 :minute 600 :lane 0)
          :cursor-visible t)))
    (cl-letf (((symbol-function 'org-timegrid--reconcile) #'ignore))
      (org-timegrid-set-mark-command))
    (should (equal (org-timegrid--region-range)
                   (cons (+ (* 102 1440) 600) (+ (* 102 1440) 600))))
    (org-timegrid--set-cursor 2 615)
    (should (equal (org-timegrid--region-range)
                   (cons (+ (* 102 1440) 600) (+ (* 102 1440) 615))))
    (org-timegrid--set-cursor 2 600)
    (should (equal (org-timegrid--region-range)
                   (cons (+ (* 102 1440) 600) (+ (* 102 1440) 600))))
    (org-timegrid--set-cursor 2 585)
    (should (equal (org-timegrid--region-range)
                   (cons (+ (* 102 1440) 585) (+ (* 102 1440) 600))))))

(ert-deftest org-timegrid-test-region-damage-keeps-cross-day-column-changes ()
  (should (equal (org-timegrid--range-difference '(100 . 200) '(100 . 150))
                 '((150 . 200))))
  (should (equal (org-timegrid--range-difference '(100 . 150) '(100 . 200))
                 nil))
  (should (equal (org-timegrid--range-difference '(100 . 300) '(150 . 250))
                 '((100 . 150) (250 . 300)))))

(ert-deftest org-timegrid-test-free-region-copy-is-text-only ()
  (let* ((org-timegrid--backend
          (org-timegrid-backend-create :name "empty"
                                       :list-function (lambda (&rest _) nil)))
         (org-timegrid--state
          (org-timegrid--calendar-state-create
           :week-start 100 :mark (+ (* 100 1440) 600) :region-active t
           :cursor (org-timegrid--cursor-state-create
                    :surface 'grid :day 0 :minute 660 :lane 0)
           :cursor-visible t))
         kill-ring)
    (cl-letf (((symbol-function 'org-timegrid--reconcile) #'ignore))
      (org-timegrid-copy-selected))
    (should (string-match-p "\n10:00 AM–11:00 AM  Free" (car kill-ring)))
    (should-not (get-text-property 0 'org-timegrid-payload (car kill-ring)))))

(ert-deftest org-timegrid-test-copy-text-groups-items-by-day ()
  (let* ((day (calendar-absolute-from-gregorian '(9 14 2026)))
         (start (+ (* day 1440) 480))
         (selection
          (list :start start :end (+ start 180)
                :events
                (list (org-timegrid-event-create
                       :title "First" :start start :end (+ start 45))
                      (org-timegrid-event-create
                       :title "Second" :start (+ start 60)
                       :end (+ start 120))))))
    (should
     (equal (org-timegrid--selection-text selection)
            (concat "Mon 14 Sep 2026\n"
                    "8:00 AM–8:45 AM  First\n"
                    "8:45 AM–9:00 AM  Free\n"
                    "9:00 AM–10:00 AM  Second\n"
                    "10:00 AM–11:00 AM  Free")))
    (should
     (equal (org-timegrid--selection-text
             (list :start start :end (+ start 1440) :events nil))
            (concat "Mon 14 Sep 2026\n8:00 AM–12:00 AM  Free\n\n"
                    "Tue 15 Sep 2026\n12:00 AM–8:00 AM  Free")))))

(ert-deftest org-timegrid-test-cut-two-headings-keeps-paste-targets ()
  (with-temp-buffer
    (org-mode)
    (insert "* First\n<2026-09-14 Mon 09:00-10:00>\n* Second\n<2026-09-14 Mon 11:00-12:00>\n")
    (let ((events (org-timegrid-org--buffer-events "test.org"))
          (org-timegrid-org-auto-save nil))
      (dolist (event events)
        (org-timegrid-org--remove-event event))
      (dolist (event events)
        (let ((target (org-timegrid-event-source event)))
          (org-timegrid-org--add-range target
                                       (org-timegrid-event-start event)
                                       (org-timegrid-event-end event))))
      (should (equal (mapcar #'org-timegrid-event-title
                             (org-timegrid-org--buffer-events "test.org"))
                     '("First" "Second"))))))

(ert-deftest org-timegrid-test-org-bulk-transaction-undoes-as-one-unit ()
  (with-temp-buffer
    (org-mode)
    (insert "* Task\n<2026-09-14 Mon 09:00-10:00>\n<2026-09-14 Mon 11:00-12:00>\n")
    (setq buffer-undo-list nil)
    (let ((events (org-timegrid-org--buffer-events "test.org"))
          (org-timegrid-org--undo-transactions nil)
          (org-timegrid-org--redo-transactions nil)
          (org-timegrid-org--undo-direction nil)
          (org-timegrid-org-auto-save nil))
      (org-timegrid-org--transaction
       (lambda ()
         (org-timegrid-org--remove-event (nth 0 events))
         (should-not (org-timegrid-org--entry-empty-p (nth 0 events)))
         (org-timegrid-org--remove-event (nth 1 events))
         (should (org-timegrid-org--entry-empty-p (nth 1 events)))))
      (should (= (length org-timegrid-org--undo-transactions) 1))
      (should-not (string-match-p "<2026" (buffer-string)))
      (org-timegrid-org--undo nil nil)
      (should (= (how-many "<2026" (point-min) (point-max)) 2))
      ;; Starting a new ordinary undo run reverses the previous run, like
      ;; native `undo'; no dedicated redo command is required.
      (org-timegrid-org--undo nil nil)
      (should-not (string-match-p "<2026" (buffer-string)))
      (org-timegrid-org--undo nil nil)
      (should (= (how-many "<2026" (point-min) (point-max)) 2)))))

(ert-deftest org-timegrid-test-org-bulk-create-removes-first-entry-too ()
  (let* ((file (make-temp-file "org-timegrid-bulk-" nil ".org"
                               "* Existing\n"))
         (org-timegrid-org-capture-file file)
         (org-timegrid-org-capture-template
          '(:target file :template "* %{title}\n%{time-range}\n"))
         (org-timegrid-org--undo-transactions nil)
         (org-timegrid-org--redo-transactions nil)
         (org-timegrid-org--undo-direction nil)
         (org-timegrid-org-auto-save nil))
    (unwind-protect
        (progn
          (org-timegrid-org--transaction
           (lambda ()
             (org-timegrid-org--create-event "First" 1065417600 1065417660)
             (org-timegrid-org--create-event "Second" 1065417720 1065417780)
             (org-timegrid-org--create-event "Third" 1065417840 1065417900)))
          (with-current-buffer (find-file-noselect file)
            (should (string-match-p "First" (buffer-string))))
          (org-timegrid-org--undo nil nil)
          (with-current-buffer (find-file-noselect file)
            (should (equal (buffer-string) "* Existing\n"))))
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
      (delete-file file))))

(ert-deftest org-timegrid-test-org-bulk-duplicate-removes-first-entry-too ()
  (let* ((source-buffer (generate-new-buffer " *timegrid-sources*"))
         (file (make-temp-file "org-timegrid-duplicates-" nil ".org"
                               "* Existing\n"))
         (org-timegrid-org-capture-file file)
         (org-timegrid-org--undo-transactions nil)
         (org-timegrid-org--redo-transactions nil)
         (org-timegrid-org--undo-direction nil)
         (org-timegrid-org-auto-save nil)
         events)
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (org-mode)
            (insert "* First\n<2026-09-14 Mon 08:00-09:00>\n"
                    "* Second\n<2026-09-14 Mon 10:00-11:00>\n"
                    "* Third\n<2026-09-14 Mon 12:00-13:00>\n")
            (setq events (org-timegrid-org--buffer-events "sources.org")))
          (org-timegrid-org--transaction
           (lambda ()
             (cl-loop for event in events
                      for start from 1065423360 by 120
                      do (org-timegrid-org--create-event
                          (org-timegrid-event-title event)
                          start (+ start 60) event))))
          (org-timegrid-org--undo nil nil)
          (with-current-buffer (find-file-noselect file)
            (should (equal (buffer-string) "* Existing\n"))))
      (when (buffer-live-p source-buffer) (kill-buffer source-buffer))
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
      (delete-file file))))

(ert-deftest org-timegrid-test-date-picker-groups-events-by-visible-day ()
  (let ((events (list
                 (org-timegrid-event-create
                  :id 'blue :title "Blue" :start (* 101 1440)
                  :end (+ (* 101 1440) 60) :color 'blue)
                 (org-timegrid-event-create
                  :id 'also-blue :title "Also blue" :start (* 101 1440)
                  :end (+ (* 101 1440) 120) :color 'blue)
                 (org-timegrid-event-create
                  :id 'trip :title "Trip" :start (* 102 1440)
                  :end (* 105 1440) :color 'green))))
    (let* ((backend (org-timegrid-backend-create
                     :name "Test"
                     :list-function (lambda (_start _end) events)))
           (days (org-timegrid-calendar--events-by-day backend 100 104)))
      (should (eq (gethash 101 days) t))
      (should (eq (gethash 102 days) t))
      (should (eq (gethash 103 days) t))
      (should-not (gethash 104 days)))
    (let* ((org-timegrid-calendar-event-predicate
            (lambda (event) (eq (org-timegrid-event-id event) 'trip)))
           (backend (org-timegrid-backend-create
                     :name "Filtered test"
                     :list-function (lambda (_start _end) events)))
           (days (org-timegrid-calendar--events-by-day backend 100 104)))
      (should-not (gethash 101 days))
      (should (eq (gethash 102 days) t))
      (should (eq (gethash 103 days) t)))))

(ert-deftest org-timegrid-test-tiles-partition-and-map-the-whole-canvas ()
  "Tiles continuously partition the canvas and own every pixel."
  (let ((org-timegrid--tile-height 54)
        ;; 24 hours at 0.9 px per minute plus the 6px top inset.
        (org-timegrid--image-height 1302)
        (org-timegrid--tile-count 24)
        (bottom 0))
    (dotimes (tile org-timegrid--tile-count)
      (pcase-let ((`(,top . ,height) (org-timegrid--tile-bounds tile)))
        (should (= top bottom))
        (should (>= height org-timegrid--tile-height))
        (setq bottom (+ top height))))
    (should (= bottom org-timegrid--image-height))
    (dotimes (pixel (ceiling org-timegrid--image-height))
      (let* ((tile (org-timegrid--tile-at-pixel pixel))
             (bounds (org-timegrid--tile-bounds tile)))
        (should (<= (car bounds) pixel))
        (should (< pixel (+ (car bounds) (cdr bounds))))
        (should (equal (org-timegrid--tiles-intersecting pixel (1+ pixel))
                       (list tile)))))))

(ert-deftest org-timegrid-test-cursor-renders-on-every-cell ()
  "Every valid grid and all-day cell renders exactly one cursor."
  (with-temp-buffer
    (org-timegrid-test--with-svg-data
      (let* ((org-timegrid-days 7)
             (org-timegrid-start-hour 0)
             (org-timegrid-end-hour 24)
             (org-timegrid--tile-width 900)
             (org-timegrid--tile-height 61)
             ;; A fractional scale makes the final tile absorb more than one
             ;; slot, exercising the same layout rule at every cursor position.
             (org-timegrid--image-height 1458.72)
             (org-timegrid--tile-count 23)
             (org-timegrid--geometry nil)
             (org-timegrid--state
              (org-timegrid--calendar-state-create
               :week-start 0 :blocks nil :cursor-visible t))
             (original-svg-rectangle (symbol-function 'svg-rectangle))
             reached-tiles)
        (cl-labels
          ((render-and-count-cursors
            (function)
            (let ((count 0)
                  value)
              (cl-letf
                  (((symbol-function 'svg-rectangle)
                    (lambda (svg x y width height &rest properties)
                      (when (equal (plist-get properties :fill-opacity)
                                   0.22)
                        (cl-incf count))
                      (apply original-svg-rectangle
                             svg x y width height properties))))
                (setq value (funcall function)))
              (cons count value))))
        (cl-letf (((symbol-function 'org-timegrid--window-width)
                   (lambda () 900))
                  ((symbol-function 'org-timegrid--pixels-per-minute)
                   (lambda () 1.008))
                  ((symbol-function 'org-timegrid--grid-top-inset)
                   (lambda () 6.72)))
          ;; Every timed cell on every day must paint once into existing
          ;; tiles.  Collecting the tiles also proves the whole canvas is
          ;; reachable, including the enlarged final tile.
          (dotimes (day org-timegrid-days)
            (cl-loop for minute from 0 below 1440
                     by org-timegrid-slot-minutes do
                     (org-timegrid--set-cursor day minute 0)
                     (pcase-let* ((`(,count . ,rendered)
                                   (render-and-count-cursors
                                    (lambda ()
                                      (org-timegrid--scene-patch (org-timegrid--build-scene)))))
                                  (tiles (cadr rendered)))
                       (should (= count 1))
                       (should tiles)
                       (dolist (tile tiles)
                         (should (<= 0 tile (1- org-timegrid--tile-count)))
                         (cl-pushnew tile reached-tiles)))))
          (should (equal (sort reached-tiles #'<)
                         (number-sequence 0 (1- org-timegrid--tile-count))))
          ;; With no all-day events, lane zero is the one valid rail cell for
          ;; each day.  It must paint once in the header and nowhere else.
          (dotimes (day org-timegrid-days)
            (org-timegrid--set-all-day-cursor day 0)
            (pcase-let ((`(,count . ,_)
                         (render-and-count-cursors
                          (lambda ()
                            (org-timegrid--scene-patch (org-timegrid--build-scene))
                            (org-timegrid--header)))))
              (should (= count 1))))))))))

(ert-deftest org-timegrid-test-backend-update-is-optimistic ()
  "A successful update changes cached state without reloading its backend."
  (let* ((week 100)
         ;; Block represents the event moved 15 minutes later.
         (old-start (+ (* week 1440) 600))
         (old-end   (+ (* week 1440) 660))
         (new-start (+ old-start 15))
         (new-end   (+ old-end   15))
         (event (org-timegrid-event-create
                 :id 'ev :title "Meeting" :start old-start :end old-end))
         (block (org-timegrid-block-create
                 :id 'ev :day 0 :start 615 :end 675
                 :title "Meeting" :time-kind 'timed :event event))
         (updated-start nil)
         calls)
    (with-temp-buffer
      (org-timegrid-mode)
      (setq-local org-timegrid--backend
                  (org-timegrid-backend-create
                   :name "test"
                   :list-function (lambda (_s _e) (list event))
                   :update-function (lambda (_ev s _e &rest _)
                                      (setq updated-start s))))
      (setq-local org-timegrid--state
                  (org-timegrid--calendar-state-create
                   :week-start week :events (list event)
                   :blocks (list block)))
      (cl-letf (((symbol-function 'org-timegrid--refresh-data)
                 (lambda () (push 'reload calls)))
                ((symbol-function 'org-timegrid--refresh)
                 (lambda (&rest _) (push 'redraw calls))))
        (org-timegrid--backend-update block))
      ;; Updater was called with the block's new absolute range.
      (should (= updated-start new-start))
      ;; A replacement snapshot updates immediately; the original stays unchanged.
      (let ((updated (car (org-timegrid--calendar-state-events org-timegrid--state))))
        (should (= (org-timegrid-event-start updated) new-start))
        (should (= (org-timegrid-event-end updated) new-end)))
      (should (= (org-timegrid-event-start event) old-start))
      (should (= (org-timegrid-event-end event) old-end))
      (should-not (org-timegrid-event-all-day event))
      ;; Only the in-memory redraw ran; the backend was not reloaded.
      (should (equal calls '(redraw))))))

(provide 'org-timegrid-test)
;;; org-timegrid-test.el ends here
