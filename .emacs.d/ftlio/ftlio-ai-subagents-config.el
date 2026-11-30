;;; ftlio-ai-subagents-config.el --- Claude Code sub-agents as buffers -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Andrew Len

;; Author: Andrew Len <root@andrewlen.com>

;;; Commentary:

;; A Claude Code session can start sub-agents: one at a time with its Agent
;; tool, or dozens from a workflow.  agent-shell is told next to nothing about
;; them, but Claude Code keeps each one's conversation in a transcript of its
;; own under the session's directory, one JSON record per line, appended to as
;; the agent works.  Each gets a read-only buffer here that follows its
;; transcript, and `ftlio/subagents' lists a shell's, which is what
;; agent-shell-hq shows under the shell (see ftlio-ai-config.el).
;;
;; They are deliberately not agent-shell buffers: there is no session behind
;; one to send a prompt to, and agent-shell picks "the shell for this project"
;; from every buffer in that mode.
;;
;; None of the files read here are documented, and they have changed between
;; Claude Code versions.

;;; Code:

(require 'map)
(require 'seq)
(require 'subr-x)

;;;; A sub-agent's buffer

(defvar-local ftlio/subagent-status nil
  "The symbol `running', `finished' or `failed'.  Nil except in a sub-agent's buffer.")

(defvar-local ftlio/subagent-label nil
  "What the agent was started to do, in a few words.")

(defvar-local ftlio/subagent-model nil
  "The id of the model the agent runs on, if known.")

(defvar-local ftlio/subagent-effort nil
  "The agent's thought level, once it has replied.")

(defvar-local ftlio/subagent--file nil
  "The transcript this buffer follows.")

(defvar-local ftlio/subagent--offset 0
  "How many bytes of the transcript have been rendered.")

(defvar-local ftlio/subagent--tools nil
  "Hash table from a tool call's id to (NAME . MARKER at its status mark).")

(defvar-local ftlio/subagent--ended nil
  "Non-nil once the transcript ends the way a finished agent's does.")

(define-derived-mode ftlio/subagent-mode special-mode "Subagent"
  "Major mode for following the transcript of a Claude Code sub-agent."
  (setq-local word-wrap t)
  (setq mode-line-process '(:eval (format ":%s" ftlio/subagent-status)))
  (setq ftlio/subagent--tools (make-hash-table :test 'equal))
  ;; Nothing here is typed, and the record of what was appended only grows.
  (buffer-disable-undo)
  ;; A transcript is only read once someone looks, or while it is being
  ;; written; this is the looking.  It also runs, with this buffer current,
  ;; for a window the buffer has just left.
  (add-hook 'window-buffer-change-functions
            (lambda (_window) (ftlio/subagent--update (current-buffer)))
            nil t))

(defun ftlio/subagent--tool-summary (input)
  "Return one line describing INPUT, the arguments of a tool call."
  (let ((text (or (map-elt input 'description)
                  ;; The first argument is the telling one for the tools
                  ;; without a description: a path, a pattern, a command.
                  (seq-some (lambda (argument)
                              (and (stringp (cdr argument)) (cdr argument)))
                            input)
                  "")))
    (truncate-string-to-width (car (split-string text "\n")) 100 nil nil t)))

(defun ftlio/subagent--insert-block (block)
  "Insert BLOCK, one content block of a transcript record, at point."
  (pcase (map-elt block 'type)
    ("text"
     (insert "\n" (agent-shell-markdown-convert (map-elt block 'text)) "\n"))
    ("thinking"
     ;; Empty when the model's reasoning was withheld.
     (unless (string-empty-p (map-elt block 'thinking))
       (insert "\n" (propertize (string-trim (map-elt block 'thinking))
                                'face 'shadow)
               "\n")))
    ("tool_use"
     (puthash (map-elt block 'id)
              (cons (map-elt block 'name) (copy-marker (point)))
              ftlio/subagent--tools)
     (insert "· "
             (propertize (map-elt block 'name) 'face 'font-lock-function-name-face)
             "  " (ftlio/subagent--tool-summary (map-elt block 'input))
             "\n")
     ;; An agent started with the Agent tool gives its report as the argument
     ;; of this call, not as a closing message.
     (when (equal (map-elt block 'name) "SubagentHandback")
       (insert "\n"
               (agent-shell-markdown-convert
                (map-nested-elt block '(input message)))
               "\n")))
    ("tool_result"
     (when-let* ((tool (gethash (map-elt block 'tool_use_id)
                                ftlio/subagent--tools)))
       (save-excursion
         (goto-char (cdr tool))
         (delete-char 1)
         (insert (if (map-elt block 'is_error)
                     (propertize "✗" 'face 'error)
                   (propertize "✓" 'face 'success))))
       ;; An agent that must answer in a fixed shape, or that reports back to
       ;; the agent that started it, ends on one of these calls instead of on
       ;; a closing message.
       (when (and (member (car tool) '("StructuredOutput" "SubagentHandback"))
                  (not (map-elt block 'is_error)))
         (setq ftlio/subagent--ended t))))))

(defun ftlio/subagent--insert-record (record)
  "Insert RECORD, one parsed line of the transcript, at point.
The transcript also holds records of API requests and attachments, and
instructions Claude Code adds on its own account, which are not part of
the conversation and are skipped."
  (when (and (member (map-elt record 'type) '("user" "assistant"))
             (not (map-elt record 'isMeta)))
    (let ((content (map-nested-elt record '(message content))))
      (setq ftlio/subagent--ended
            (equal (map-nested-elt record '(message stop_reason)) "end_turn"))
      ;; A failed API request is recorded as a reply from a model called
      ;; "<synthetic>".
      (when (and (equal (map-elt record 'type) "assistant")
                 (not (map-elt record 'isApiErrorMessage)))
        (setq ftlio/subagent-model (map-nested-elt record '(message model))
              ftlio/subagent-effort (map-elt record 'effort)))
      (if (stringp content)
          (insert "\n" (propertize "Prompt" 'face 'bold) "\n" content "\n")
        (mapc #'ftlio/subagent--insert-block content)))))

(defun ftlio/subagent--read ()
  "Render what has been added to this buffer's transcript since the last call."
  (let ((file ftlio/subagent--file)
        (offset ftlio/subagent--offset)
        (records nil))
    ;; Unibyte, so that positions are file offsets and a line that is still
    ;; being written can be left for the next call.
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally file nil offset)
      (while (save-excursion (search-forward "\n" nil t))
        ;; A line that has ended is complete: one that does not parse now
        ;; never will, and would be tried again every time.
        (ignore-error json-error
          (push (json-parse-buffer :object-type 'alist :array-type 'list
                                   :null-object nil :false-object nil)
                records))
        (forward-line 1))
      (setq offset (+ offset (1- (point)))))
    (setq ftlio/subagent--offset offset)
    (when records
      ;; Whoever is reading the end keeps reading the end.
      (let ((inhibit-read-only t)
            (at-end (eobp))
            (windows (seq-filter (lambda (window)
                                   (= (window-point window) (point-max)))
                                 (get-buffer-window-list nil nil t))))
        (save-excursion
          (goto-char (point-max))
          (dolist (record (nreverse records))
            ;; The records are not documented and are not read again, so one
            ;; of a shape not seen before costs itself, not those after it.
            (with-demoted-errors "Sub-agent transcript: %S"
              (ftlio/subagent--insert-record record))))
        (when at-end
          (goto-char (point-max)))
        (dolist (window windows)
          (set-window-point window (point-max)))))))

(defun ftlio/subagent--description (file)
  "Return what Claude Code says of the sub-agent whose transcript is FILE.
An alist, or nil while the file that holds it is still being written."
  (with-temp-buffer
    (insert-file-contents (concat (file-name-sans-extension file) ".meta.json"))
    (ignore-error json-error
      (json-parse-buffer :object-type 'alist :null-object nil :false-object nil))))

(defun ftlio/subagent--update (buffer)
  "Bring the sub-agent BUFFER up to date with its transcript."
  (with-current-buffer buffer
    (when-let* ((attributes (file-attributes ftlio/subagent--file)))
      ;; An agent that is killed, or whose session dies, writes no ending, so
      ;; one that has written nothing for half an hour is taken to be gone.
      ;; Tools are given ten minutes at most, so a live agent is not that
      ;; quiet.
      (let ((recent (< (float-time
                        (time-since (file-attribute-modification-time attributes)))
                       1800)))
        ;; A session can have hundreds of these, a megabyte each, so the old
        ;; ones are left unread until they are looked at.
        (when (or recent (get-buffer-window buffer t))
          (ftlio/subagent--read))
        (setq ftlio/subagent-status
              (cond (ftlio/subagent--ended 'finished)
                    ;; Unread, so how it ended is not known yet.
                    ((not recent)
                     (if (zerop ftlio/subagent--offset) 'finished 'failed))
                    ;; Interrupting an agent is the one ending Claude Code
                    ;; does note at once.
                    ((map-elt (ftlio/subagent--description ftlio/subagent--file)
                              'stoppedByUser)
                     'failed)
                    (t 'running)))))))

;;;; A shell's sub-agents

(defvar-local ftlio/subagents--known nil
  "In a shell, an alist of (TRANSCRIPT . BUFFER) for its sub-agents, as found.
A killed buffer stays in it, so that its sub-agent is not given another.")

(defun ftlio/subagents (shell)
  "Return the buffers of the sub-agents of the agent shell SHELL.
They are in the order they were found, which is the order they started
in, except that those found together, as when a session is resumed, are
in the order Claude Code last wrote their descriptions."
  (seq-filter #'buffer-live-p
              (mapcar #'cdr (buffer-local-value 'ftlio/subagents--known shell))))

(defun ftlio/subagents--directory (shell)
  "Return the directory Claude Code keeps the sub-agents of SHELL's session in.
Nil if it has none, or SHELL is another agent's."
  (let* ((state (buffer-local-value 'agent-shell--state shell))
         (id (map-nested-elt state '(:session :id))))
    (when (and id (eq (map-nested-elt state '(:agent-config :identifier))
                      'claude-code))
      ;; Claude Code names a session's project directory after the directory
      ;; it started in, with some characters replaced and long names hashed;
      ;; the session id finds it without knowing how.
      (car (file-expand-wildcards
            (expand-file-name
             (concat "projects/*/" id "/subagents")
             (or (seq-some (lambda (variable)
                             (and (string-prefix-p "CLAUDE_CONFIG_DIR=" variable)
                                  (string-remove-prefix "CLAUDE_CONFIG_DIR=" variable)))
                           (map-nested-elt state '(:client :environment-variables)))
                 "~/.claude")))))))

(defun ftlio/subagents--discover (shell)
  "Give each sub-agent of SHELL's session a buffer, if it has none yet."
  (when-let* ((directory (ftlio/subagents--directory shell)))
    ;; From the shell, so that the buffers take its directory.
    (with-current-buffer shell
      ;; Agents the session started itself are in DIRECTORY, and those of
      ;; each workflow it ran in a directory of their own below it.  Each has
      ;; a file describing it, written as it starts, beside its transcript.
      (dolist (file (mapcar
                     (lambda (description)
                       (concat (string-remove-suffix ".meta.json" description)
                               ".jsonl"))
                     (sort (directory-files-recursively
                            directory "\\`agent-.*\\.meta\\.json\\'")
                           :key (lambda (description)
                                  (float-time (file-attribute-modification-time
                                               (file-attributes description)))))))
        (unless (assoc file ftlio/subagents--known)
          ;; Left for the next look if the description is not all there yet.
          (when-let* ((description (ftlio/subagent--description file))
                      ;; A few agents have no description, and a workflow can
                      ;; put anything in one, where hq needs one line.
                      (label (string-clean-whitespace
                              (or (map-elt description 'description)
                                  (map-elt description 'agentType)
                                  "sub-agent")))
                      (buffer (generate-new-buffer (format "*%s*" label))))
            (with-current-buffer buffer
              (ftlio/subagent-mode)
              ;; Its transcript may not exist yet.
              (setq ftlio/subagent-status 'running
                    ftlio/subagent-label label
                    ftlio/subagent-model (map-elt description 'model)
                    ftlio/subagent--file file))
            (setq ftlio/subagents--known
                  (append ftlio/subagents--known (list (cons file buffer))))))))))

(defun ftlio/subagents--refresh ()
  "Find new sub-agents of every shell, and bring their buffers up to date."
  (dolist (shell (agent-shell-buffers))
    (ftlio/subagents--discover shell)
    (mapc #'ftlio/subagent--update (ftlio/subagents shell))))

(defvar ftlio/subagents--timer nil
  "The timer that runs `ftlio/subagents--refresh'.")

(defun ftlio/subagents--follow ()
  "Follow the sub-agents of the shell in this buffer."
  (let ((shell (current-buffer)))
    ;; Claude Code says nothing when it starts a sub-agent or one writes to
    ;; its transcript, and a file watch would be needed on every transcript,
    ;; so look every two seconds, which is how often hq redraws.
    (unless ftlio/subagents--timer
      (setq ftlio/subagents--timer
            (run-with-timer 2 2 #'ftlio/subagents--refresh)))
    (agent-shell-subscribe-to
     :shell-buffer shell :event 'clean-up
     :on-event (lambda (_event)
                 (mapc #'kill-buffer (ftlio/subagents shell))))))

(add-hook 'agent-shell-mode-hook #'ftlio/subagents--follow)

(provide 'ftlio-ai-subagents-config)

;;; ftlio-ai-subagents-config.el ends here
