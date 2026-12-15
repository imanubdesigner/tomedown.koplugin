std = "luajit"
max_line_length = false

read_globals = {
    "G_reader_settings",
}

-- KOReader / TomeDown conventions:
-- * `_` is gettext, so unused placeholders use `__`, `___`, etc.
-- * KOReader widget/plugin methods often declare `self` without using it.
ignore = {
    "211/^_+$",
    "212/^self$",
    "213/^_+$",
    "423/^_+$",
    "431/^_+$",
    "433/^_+$",
}

files["tests/**"] = {
    globals = {
        "G_reader_settings",
    },
    ignore = {
        -- Test stubs mirror KOReader method signatures and test scripts reuse local names.
        "122/os",
        "211",
        "212",
        "231/^_+$",
        "311",
        "411",
        "421",
        "431",
        "432/^self$",
    },
}
