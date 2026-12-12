import json

from gen import v14_cut_ok, v14_pair, v14_target

SEL = "We can store the paint cans on the top shelf for now. The rest goes in the shed, which we cleared out on Sunday."


def test_cut_phrase_mid_sentence():
    assert v14_cut_ok(SEL, "for now", "We can store the paint cans on the top shelf. The rest goes in the shed, which we cleared out on Sunday.")


def test_cut_clause_takes_its_comma():
    assert v14_cut_ok(SEL, "which we cleared out on Sunday", "We can store the paint cans on the top shelf for now. The rest goes in the shed.")
    assert not v14_cut_ok(SEL, "which we cleared out on Sunday", "We can store the paint cans on the top shelf for now. The rest goes in the shed,.")


def test_cut_whole_sentence_and_sentence_opener():
    assert v14_cut_ok(SEL, "We can store the paint cans on the top shelf for now.", "The rest goes in the shed, which we cleared out on Sunday.")
    assert v14_cut_ok("Honestly, the plan works. Let's go.", "Honestly", "The plan works. Let's go.")


def test_cut_must_keep_everything_else():
    assert not v14_cut_ok(SEL, "for now", "We can keep the paint cans on the top shelf. The rest goes in the shed, which we cleared out on Sunday.")
    assert not v14_cut_ok(SEL, "for now", SEL)  # nothing cut
    assert not v14_cut_ok(SEL, "the attic", SEL.replace(" for now", ""))  # X isn't there
    assert not v14_cut_ok(SEL, "for now", "We can store the paint cans on the top shelf.  The rest goes in the shed, which we cleared out on Sunday.")


CUT = {"utterance": "cut for now", "x_said": "for now", "x_selection": "for now", "present_selection": SEL,
       "result": SEL.replace(" for now", ""), "absent_selection": SEL.replace("for now", "until Friday")}


def test_cut_pair():
    present, absent = v14_pair("cut", CUT)
    assert present["rule"] == {"action": "correct", "text": CUT["result"], "cut": "for now"}
    assert absent["rule"]["text"] == "" and absent["selection"] == CUT["absent_selection"]
    assert v14_pair("cut", CUT | {"utterance": "cut the bit at the end"}) == "not said"
    assert v14_pair("cut", CUT | {"result": "We can store the cans on the top shelf. " + SEL.split(". ")[1]}) == "seam"
    assert v14_pair("cut", CUT | {"absent_selection": SEL}) == "absent"


SOUND = {"utterance": "change callo way to Hartley", "x_said": "callo way", "w_selection": "Calloway",
         "y_written": "Hartley", "sound_selection": "Send the draft to Calloway by noon. He signs off on the budget.",
         "control_selection": "Send the draft to Nakamura by noon. He signs off on the budget."}


def test_sound_pair_changes_only_the_sound_alike_word():
    present, control = v14_pair("sound", SOUND)
    assert present["rule"]["text"] == "Send the draft to Hartley by noon. He signs off on the budget."
    assert control["rule"]["text"] == "" and control["cat"] == "e-change-sound-absent"


def test_sound_pair_rejects_literal_unlike_and_bad_control():
    literal = SOUND | {"utterance": "change calloway to Hartley", "x_said": "calloway"}
    assert v14_pair("sound", literal) == "present"  # X as said is in the passage
    hyphen = {"utterance": "change callo way to Hartley", "w_selection": "Callo-way",
              "sound_selection": SOUND["sound_selection"].replace("Calloway", "Callo-way")}
    assert v14_pair("sound", SOUND | hyphen) == "not loose"  # the same words, only spelled apart
    assert v14_pair("sound", SOUND | {"utterance": "change bramble to Hartley", "x_said": "bramble"}) == "not loose"
    assert v14_pair("sound", SOUND | {"control_selection": SOUND["sound_selection"]}) == "control"
    said_in_passage = SOUND | {"sound_selection": "Ask callo way about Calloway's draft. He signs off on the budget."}
    assert v14_pair("sound", said_in_passage) == "present"


def test_change_pair_uses_cc_item():
    row = {"utterance": "change Thursday to Monday", "x_said": "Thursday", "x_selection": "Thursday",
           "y_written": "Monday", "present_selection": "The movers come on Thursday. Pack the books first.",
           "absent_selection": "The movers come on Saturday. Pack the books first."}
    present, absent = v14_pair("change", row)
    assert present["rule"]["text"] == "The movers come on Monday. Pack the books first."
    assert absent["rule"]["text"] == ""
    assert v14_pair("change", row | {"absent_selection": row["present_selection"]}) == "absent"


def target(it, label, output, reply=None):
    t = v14_target(it, {"label": label, "output": output, "reply": reply})
    return t and json.loads(t)["text"]


def test_target_nothing_to_do():
    _, absent = v14_pair("cut", CUT)
    sel = absent["selection"]
    assert target(absent, "Nothing", "") == ""
    assert target(absent, "Corrected", sel) == ""
    assert target(absent, "error", "Couldn't find which word to change", json.dumps({"action": "correct", "text": sel})) == ""
    assert target(absent, "Corrected", sel.replace("Friday", "Monday")) is None


def test_target_cut_takes_a_tidy_teacher_reply():
    present, _ = v14_pair("cut", CUT)
    assert target(present, "Corrected", CUT["result"]) == CUT["result"]
    assert target(present, "Edited", CUT["result"]) == CUT["result"]
    assert target(present, "Corrected", CUT["result"].replace("store", "keep")) is None
    assert target(present, "insertAfter", CUT["result"]) is None


def test_target_sound_must_land_on_w():
    present, _ = v14_pair("sound", SOUND)
    assert target(present, "Corrected", present["rule"]["text"]) == present["rule"]["text"]
    assert target(present, "Corrected", "Send the draft to Calloway by noon. Hartley signs off on the budget.") is None


def test_target_sound_placed_by_code_takes_the_writers_case():
    present, _ = v14_pair("sound", SOUND)
    said = "Send the draft to hartley by noon. He signs off on the budget."
    assert target(present, "Corrected", said) == present["rule"]["text"]  # changeBySound: no model reply
    assert target(present, "Corrected", said, reply='{"action":"correct","text":"' + said + '"}') is None
