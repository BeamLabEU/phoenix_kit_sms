# Dialyzer warnings that are artefacts of a dependency's opaque types rather
# than defects here. Keep this list short and justified, scoped to one file and
# one warning type each, so real issues elsewhere still surface.
[
  # Gettext.Backend expands into a `Gettext.Plural.plural/2` call built from an
  # inline %Expo.PluralForms{} literal; that struct is @opaque in Expo. Known
  # upstream false positive, the same entry every phoenix_kit_* package with its
  # own Gettext backend carries.
  {"lib/phoenix_kit_sms/gettext.ex", :call_without_opaque},

  # Ecto.Multi is @opaque: piping a bare `Multi.new()` into `Multi.run/3` reads
  # as an opaque-subterm mismatch although the call is correct. Same entry as
  # phoenix_kit_catalogue / phoenix_kit_inbox.
  {"lib/phoenix_kit_sms/held.ex", :call_without_opaque},
  {"lib/phoenix_kit_sms/messages.ex", :call_without_opaque}
]
