local _ = require("gettext")

return {
    fullname = _("BeeLine Reader"),
    description = _("Applies a per-line reading gradient so the eye is guided from the end of one line to the start of the next. Uses a grey fade on e-ink and a colour palette on colour screens, and works on any document KOReader renders, because it colours the finished page rather than the text."),
}
