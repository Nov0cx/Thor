-- Common Lisp: special forms and macros, constants, keywords (`:name`),
-- characters, strings, line and nested block comments, and names after the
-- defining forms.

thor.register_language {
    name       = "Common Lisp",
    extensions = { ".lisp", ".lsp", ".cl", ".asd" },
    grammar    = thor.lexer {
        ident            = { first = "a-zA-Z_*+!?<>=/%&^~$.\\-", rest = "a-zA-Z0-9_*+!?<>=/%&^~$.:\\-" },
        case_insensitive = true,
        keywords         = {
            keyword  = {
                "defun", "defmacro", "defvar", "defparameter", "defconstant", "defclass", "defmethod",
                "defgeneric", "defstruct", "defpackage", "deftype", "define-condition", "in-package",
                "let", "let*", "flet", "labels", "macrolet", "lambda", "if", "when", "unless", "cond",
                "case", "ecase", "typecase", "etypecase", "progn", "prog1", "block", "return", "return-from",
                "loop", "do", "do*", "dolist", "dotimes", "setf", "setq", "psetf", "incf", "decf", "push",
                "pop", "and", "or", "not", "quote", "function", "declare", "the", "tagbody", "go", "catch",
                "throw", "unwind-protect", "handler-case", "handler-bind", "restart-case", "ignore-errors",
                "multiple-value-bind", "destructuring-bind", "with-slots", "with-accessors",
                "with-open-file", "eval-when", "load-time-value", "locally",
            },
            constant = { "t", "nil" },
        },
        numbers          = { float = true, exponent = true },
        strings          = { { '"', escape = "\\", multiline = true } },
        comments         = { line = ";", block = { "#|", "|#" }, nested = true },
        brackets         = { { "(", ")" } },
        declares         = {
            defun = "function", defmacro = "function", defgeneric = "function", defmethod = "function",
            defclass = "type", defstruct = "type", deftype = "type", defvar = "variable",
            defparameter = "variable", defconstant = "constant", defpackage = "namespace",
        },
        patterns         = {
            { match = [=[:[^\s()'"`;,]+]=], scope = "constant" },
            { match = [=[#\\(\w+|.)]=], scope = "character" },
            { match = [=[#[':+\-]]=], scope = "operator" },
            { match = [=[['`,@]]=], scope = "operator" },
        },
    },
}
