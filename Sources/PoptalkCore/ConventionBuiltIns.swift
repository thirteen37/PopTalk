import Foundation

extension ConventionRuleSet {
    /// The bundled rules file (#199), in the format of the user's `convention-rules.json`. A unit test runs the load
    /// checks on it. Adding or changing a rule here needs the history replay (`scripts/replay.zsh current
    /// conventions:bench/conventions-fixture.json`) before it ships; the user's own rules don't.
    /// Left out for now: "6:00pm" → "6pm" (needs a filter that drops zeros), date order ("Dec 9" / "9 Dec" clashes
    /// with the ordinal rule's examples), thousands separators (typed IDs and zip codes would count as "no commas"),
    /// seconds ("the 90s"), and centre/grey ("Control Center", the surname Gray). "6m", "6 m", "5g" and "5h" are
    /// counted but never rewritten from (`rewriteFrom`): they may be millions, minutes or 5G.
    public static let builtInJSON = #"""
    [
      {"id": "time.ampm", "name": "Times", "forms": [
        {"id": "compact_lower", "example": "6:30pm", "match": "(?<h>1[0-2]|0?[1-9])(?::(?<m>[0-5]\\d))?(?<ap>[ap])m", "write": "{h}{m?:}{ap|lower}m"},
        {"id": "spaced_lower", "example": "6:30 pm", "match": "(?<h>1[0-2]|0?[1-9])(?::(?<m>[0-5]\\d))? (?<ap>[ap])m", "write": "{h}{m?:} {ap|lower}m"},
        {"id": "compact_caps", "example": "6:30PM", "match": "(?<h>1[0-2]|0?[1-9])(?::(?<m>[0-5]\\d))?(?<ap>[AP])M", "write": "{h}{m?:}{ap|upper}M"},
        {"id": "spaced_caps", "example": "6:30 PM", "match": "(?<h>1[0-2]|0?[1-9])(?::(?<m>[0-5]\\d))? (?<ap>[AP])M", "write": "{h}{m?:} {ap|upper}M"},
        {"id": "dotted", "example": "6:30 p.m.", "match": "(?<h>1[0-2]|0?[1-9])(?::(?<m>[0-5]\\d))? (?<ap>[ap])\\.m\\.", "write": "{h}{m?:} {ap|lower}.m."}]},

      {"id": "unit.meter", "name": "Length and weight units", "pool": "unit.length", "forms": [
        {"id": "compact", "example": "6m", "match": "(?<n>\\d+(?:\\.\\d+)?)m", "write": "{n}m", "rewriteFrom": false},
        {"id": "spaced", "example": "6 m", "match": "(?<n>\\d+(?:\\.\\d+)?) m", "write": "{n} m", "rewriteFrom": false},
        {"id": "word", "example": "6 meters", "match": "(?<n>\\d+(?:\\.\\d+)?) met(?:er|re)s?", "write": "{n} meter{n|s}"}]},
      {"id": "unit.kilometer", "name": "Length and weight units", "pool": "unit.length", "forms": [
        {"id": "compact", "example": "6km", "match": "(?<n>\\d+(?:\\.\\d+)?)km", "write": "{n}km"},
        {"id": "spaced", "example": "6 km", "match": "(?<n>\\d+(?:\\.\\d+)?) km", "write": "{n} km"},
        {"id": "word", "example": "6 kilometers", "match": "(?<n>\\d+(?:\\.\\d+)?) kilomet(?:er|re)s?", "write": "{n} kilometer{n|s}"}]},
      {"id": "unit.centimeter", "name": "Length and weight units", "pool": "unit.length", "forms": [
        {"id": "compact", "example": "6cm", "match": "(?<n>\\d+(?:\\.\\d+)?)cm", "write": "{n}cm"},
        {"id": "spaced", "example": "6 cm", "match": "(?<n>\\d+(?:\\.\\d+)?) cm", "write": "{n} cm"},
        {"id": "word", "example": "6 centimeters", "match": "(?<n>\\d+(?:\\.\\d+)?) centimet(?:er|re)s?", "write": "{n} centimeter{n|s}"}]},
      {"id": "unit.millimeter", "name": "Length and weight units", "pool": "unit.length", "forms": [
        {"id": "compact", "example": "6mm", "match": "(?<n>\\d+(?:\\.\\d+)?)mm", "write": "{n}mm"},
        {"id": "spaced", "example": "6 mm", "match": "(?<n>\\d+(?:\\.\\d+)?) mm", "write": "{n} mm"},
        {"id": "word", "example": "6 millimeters", "match": "(?<n>\\d+(?:\\.\\d+)?) millimet(?:er|re)s?", "write": "{n} millimeter{n|s}"}]},
      {"id": "unit.kilogram", "name": "Length and weight units", "pool": "unit.length", "forms": [
        {"id": "compact", "example": "5kg", "match": "(?<n>\\d+(?:\\.\\d+)?)kg", "write": "{n}kg"},
        {"id": "spaced", "example": "5 kg", "match": "(?<n>\\d+(?:\\.\\d+)?) kg", "write": "{n} kg"},
        {"id": "word", "example": "5 kilograms", "match": "(?<n>\\d+(?:\\.\\d+)?) kilo(?:gram)?s?", "write": "{n} kilogram{n|s}"}]},
      {"id": "unit.gram", "name": "Length and weight units", "pool": "unit.length", "forms": [
        {"id": "compact", "example": "5g", "match": "(?<n>\\d+(?:\\.\\d+)?)g", "write": "{n}g", "rewriteFrom": false},
        {"id": "spaced", "example": "5 g", "match": "(?<n>\\d+(?:\\.\\d+)?) g", "write": "{n} g"},
        {"id": "word", "example": "5 grams", "match": "(?<n>\\d+(?:\\.\\d+)?) grams?", "write": "{n} gram{n|s}"}]},
      {"id": "unit.milliliter", "name": "Length and weight units", "pool": "unit.length", "forms": [
        {"id": "compact", "example": "5ml", "match": "(?<n>\\d+(?:\\.\\d+)?)ml", "write": "{n}ml"},
        {"id": "spaced", "example": "5 ml", "match": "(?<n>\\d+(?:\\.\\d+)?) ml", "write": "{n} ml"},
        {"id": "word", "example": "5 milliliters", "match": "(?<n>\\d+(?:\\.\\d+)?) millilit(?:er|re)s?", "write": "{n} milliliter{n|s}"}]},

      {"id": "unit.kilobyte", "name": "Data sizes", "pool": "unit.data", "forms": [
        {"id": "compact", "example": "5KB", "match": "(?<n>\\d+(?:\\.\\d+)?)KB", "write": "{n}KB"},
        {"id": "spaced", "example": "5 KB", "match": "(?<n>\\d+(?:\\.\\d+)?) KB", "write": "{n} KB"},
        {"id": "word", "example": "5 kilobytes", "match": "(?<n>\\d+(?:\\.\\d+)?) kilobytes?", "write": "{n} kilobyte{n|s}"}]},
      {"id": "unit.megabyte", "name": "Data sizes", "pool": "unit.data", "forms": [
        {"id": "compact", "example": "5MB", "match": "(?<n>\\d+(?:\\.\\d+)?)MB", "write": "{n}MB"},
        {"id": "spaced", "example": "5 MB", "match": "(?<n>\\d+(?:\\.\\d+)?) MB", "write": "{n} MB"},
        {"id": "word", "example": "5 megabytes", "match": "(?<n>\\d+(?:\\.\\d+)?) megabytes?", "write": "{n} megabyte{n|s}"}]},
      {"id": "unit.gigabyte", "name": "Data sizes", "pool": "unit.data", "forms": [
        {"id": "compact", "example": "5GB", "match": "(?<n>\\d+(?:\\.\\d+)?)GB", "write": "{n}GB"},
        {"id": "spaced", "example": "5 GB", "match": "(?<n>\\d+(?:\\.\\d+)?) GB", "write": "{n} GB"},
        {"id": "word", "example": "5 gigabytes", "match": "(?<n>\\d+(?:\\.\\d+)?) gigabytes?", "write": "{n} gigabyte{n|s}"}]},
      {"id": "unit.terabyte", "name": "Data sizes", "pool": "unit.data", "forms": [
        {"id": "compact", "example": "5TB", "match": "(?<n>\\d+(?:\\.\\d+)?)TB", "write": "{n}TB"},
        {"id": "spaced", "example": "5 TB", "match": "(?<n>\\d+(?:\\.\\d+)?) TB", "write": "{n} TB"},
        {"id": "word", "example": "5 terabytes", "match": "(?<n>\\d+(?:\\.\\d+)?) terabytes?", "write": "{n} terabyte{n|s}"}]},

      {"id": "unit.hour", "name": "Durations", "pool": "unit.time", "forms": [
        {"id": "compact", "example": "5h", "match": "(?<n>\\d+(?:\\.\\d+)?)h", "write": "{n}h", "rewriteFrom": false},
        {"id": "spaced", "example": "5 h", "match": "(?<n>\\d+(?:\\.\\d+)?) h", "write": "{n} h"},
        {"id": "word", "example": "5 hours", "match": "(?<n>\\d+(?:\\.\\d+)?) hours?", "write": "{n} hour{n|s}"}]},
      {"id": "unit.minute", "name": "Durations", "pool": "unit.time", "forms": [
        {"id": "compact", "example": "5min", "match": "(?<n>\\d+(?:\\.\\d+)?)min", "write": "{n}min"},
        {"id": "spaced", "example": "5 min", "match": "(?<n>\\d+(?:\\.\\d+)?) min", "write": "{n} min"},
        {"id": "word", "example": "5 minutes", "match": "(?<n>\\d+(?:\\.\\d+)?) minutes?", "write": "{n} minute{n|s}"}]},
      {"id": "unit.millisecond", "name": "Durations", "pool": "unit.time", "forms": [
        {"id": "compact", "example": "200ms", "match": "(?<n>\\d+(?:\\.\\d+)?)ms", "write": "{n}ms"},
        {"id": "spaced", "example": "200 ms", "match": "(?<n>\\d+(?:\\.\\d+)?) ms", "write": "{n} ms"},
        {"id": "word", "example": "200 milliseconds", "match": "(?<n>\\d+(?:\\.\\d+)?) milliseconds?", "write": "{n} millisecond{n|s}"}]},

      {"id": "money.cents", "name": "Whole amounts", "forms": [
        {"id": "whole", "example": "$5", "match": "\\$(?<d>\\d{1,3}(?:,\\d{3})+|\\d+)(?!\\.\\d)", "write": "${d}"},
        {"id": "cents", "example": "$5.00", "match": "\\$(?<d>\\d{1,3}(?:,\\d{3})+|\\d+)\\.00", "write": "${d}.00"}]},
      {"id": "percent", "name": "Percentages", "forms": [
        {"id": "sign", "example": "5%", "match": "(?<n>\\d+(?:\\.\\d+)?)%", "write": "{n}%"},
        {"id": "word", "example": "5 percent", "match": "(?<n>\\d+(?:\\.\\d+)?) percent", "write": "{n} percent"}]},
      {"id": "date.ordinal", "name": "Dates", "forms": [
        {"id": "plain", "example": "Dec 9", "match": "(?<mon>(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sept?|Oct|Nov|Dec)\\.?|January|February|March|April|June|July|August|September|October|November|December) (?<d>3[01]|[12]\\d|[1-9])", "write": "{mon} {d}"},
        {"id": "ordinal", "example": "Dec 9th", "match": "(?<mon>(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sept?|Oct|Nov|Dec)\\.?|January|February|March|April|June|July|August|September|October|November|December) (?<d>3[01]|[12]\\d|[1-9])(?:st|nd|rd|th)", "write": "{mon} {d|ordinal}"}]},

      {"id": "spell.okay", "name": "OK", "forms": [
        {"id": "okay", "example": "okay", "match": "[Oo]kay", "write": "okay"},
        {"id": "OK", "example": "OK", "match": "OK", "write": "OK"},
        {"id": "ok", "example": "ok", "match": "[Oo]k", "write": "ok"}]},
      {"id": "spell.alright", "name": "Alright", "forms": [
        {"id": "alright", "example": "alright", "match": "[Aa]lright", "write": "alright"},
        {"id": "all_right", "example": "all right", "match": "[Aa]ll right", "write": "all right"}]},

      {"id": "spell.color", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "color", "match": "(?<c>[Cc])olor(?<x>s|ed|ing|ful)?", "write": "{c}olor{x}"},
        {"id": "uk", "example": "colour", "match": "(?<c>[Cc])olour(?<x>s|ed|ing|ful)?", "write": "{c}olour{x}"}]},
      {"id": "spell.favorite", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "favorite", "match": "(?<c>[Ff])avorite(?<x>s|d)?", "write": "{c}avorite{x}"},
        {"id": "uk", "example": "favourite", "match": "(?<c>[Ff])avourite(?<x>s|d)?", "write": "{c}avourite{x}"}]},
      {"id": "spell.behavior", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "behavior", "match": "(?<c>[Bb])ehavior(?<x>s|al)?", "write": "{c}ehavior{x}"},
        {"id": "uk", "example": "behaviour", "match": "(?<c>[Bb])ehaviour(?<x>s|al)?", "write": "{c}ehaviour{x}"}]},
      {"id": "spell.neighbor", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "neighbor", "match": "(?<c>[Nn])eighbor(?<x>s|hood|hoods|ing)?", "write": "{c}eighbor{x}"},
        {"id": "uk", "example": "neighbour", "match": "(?<c>[Nn])eighbour(?<x>s|hood|hoods|ing)?", "write": "{c}eighbour{x}"}]},
      {"id": "spell.flavor", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "flavor", "match": "(?<c>[Ff])lavor(?<x>s|ed|ing|ful)?", "write": "{c}lavor{x}"},
        {"id": "uk", "example": "flavour", "match": "(?<c>[Ff])lavour(?<x>s|ed|ing|ful)?", "write": "{c}lavour{x}"}]},
      {"id": "spell.humor", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "humor", "match": "(?<c>[Hh])umor(?<x>s|ed)?", "write": "{c}umor{x}"},
        {"id": "uk", "example": "humour", "match": "(?<c>[Hh])umour(?<x>s|ed)?", "write": "{c}umour{x}"}]},
      {"id": "spell.organize", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "organize", "match": "(?<c>[Oo])rganiz(?<x>e|es|ed|ing|er|ers|ation|ations)", "write": "{c}rganiz{x}"},
        {"id": "uk", "example": "organise", "match": "(?<c>[Oo])rganis(?<x>e|es|ed|ing|er|ers|ation|ations)", "write": "{c}rganis{x}"}]},
      {"id": "spell.realize", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "realize", "match": "(?<c>[Rr])ealiz(?<x>e|es|ed|ing)", "write": "{c}ealiz{x}"},
        {"id": "uk", "example": "realise", "match": "(?<c>[Rr])ealis(?<x>e|es|ed|ing)", "write": "{c}ealis{x}"}]},
      {"id": "spell.recognize", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "recognize", "match": "(?<c>[Rr])ecogniz(?<x>e|es|ed|ing|able)", "write": "{c}ecogniz{x}"},
        {"id": "uk", "example": "recognise", "match": "(?<c>[Rr])ecognis(?<x>e|es|ed|ing|able)", "write": "{c}ecognis{x}"}]},
      {"id": "spell.apologize", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "apologize", "match": "(?<c>[Aa])pologiz(?<x>e|es|ed|ing)", "write": "{c}pologiz{x}"},
        {"id": "uk", "example": "apologise", "match": "(?<c>[Aa])pologis(?<x>e|es|ed|ing)", "write": "{c}pologis{x}"}]},
      {"id": "spell.prioritize", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "prioritize", "match": "(?<c>[Pp])rioritiz(?<x>e|es|ed|ing)", "write": "{c}rioritiz{x}"},
        {"id": "uk", "example": "prioritise", "match": "(?<c>[Pp])rioritis(?<x>e|es|ed|ing)", "write": "{c}rioritis{x}"}]},
      {"id": "spell.summarize", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "summarize", "match": "(?<c>[Ss])ummariz(?<x>e|es|ed|ing)", "write": "{c}ummariz{x}"},
        {"id": "uk", "example": "summarise", "match": "(?<c>[Ss])ummaris(?<x>e|es|ed|ing)", "write": "{c}ummaris{x}"}]},
      {"id": "spell.customize", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "customize", "match": "(?<c>[Cc])ustomiz(?<x>e|es|ed|ing|ation)", "write": "{c}ustomiz{x}"},
        {"id": "uk", "example": "customise", "match": "(?<c>[Cc])ustomis(?<x>e|es|ed|ing|ation)", "write": "{c}ustomis{x}"}]},
      {"id": "spell.canceled", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "canceled", "match": "(?<c>[Cc])ancel(?<x>ed|ing)", "write": "{c}ancel{x}"},
        {"id": "uk", "example": "cancelled", "match": "(?<c>[Cc])ancell(?<x>ed|ing)", "write": "{c}ancell{x}"}]},
      {"id": "spell.traveled", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "traveled", "match": "(?<c>[Tt])ravel(?<x>ed|ing|er|ers)", "write": "{c}ravel{x}"},
        {"id": "uk", "example": "travelled", "match": "(?<c>[Tt])ravell(?<x>ed|ing|er|ers)", "write": "{c}ravell{x}"}]},
      {"id": "spell.defense", "name": "US or UK spelling", "pool": "spell.region", "forms": [
        {"id": "us", "example": "defense", "match": "(?<c>[Dd])efense(?<x>s)?", "write": "{c}efense{x}"},
        {"id": "uk", "example": "defence", "match": "(?<c>[Dd])efence(?<x>s)?", "write": "{c}efence{x}"}]}
    ]
    """#
}
