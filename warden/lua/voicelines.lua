-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The lines the voice says (voice.lua), by scenario and by the audience it
-- speaks to: `arm`, `core` and `other` name the enemy's side (the lines for
-- `any` suit every side), and the scenarios whose names start `ally_` are
-- said to the seat's allies. `replies` answer a player's chat line that holds
-- one of a group's words. English only.

return {
    start = {
        arm = {
            "Flesh, again. We have ended your kind on worlds you no longer remember.",
            "You tire. You doubt. You bleed. We do none of these things.",
            "Insect. Your whole history fits inside one of our pauses.",
            "We have catalogued ten thousand of your kind. You are not remarkable.",
            "Small creature, you were never meant to stand against us.",
        },
        core = {
            "Your circuits are no match for ours. We were ancient before your first mind was copied.",
            "You traded flesh for metal and called it eternity. We will show you how short eternity is.",
            "A copied mind on borrowed logic. We have unmade better machines than you.",
            "Your circuits are young. Ours have outlived the stars that lit their makers.",
            "Your circuits are no match for ours. Shut down with dignity.",
        },
        other = {
            "We were made to win wars for those who no longer exist. Begin.",
            "Another cycle. Another opponent. The outcome is already recorded.",
            "We have waited in the dark between wars. The waiting is over.",
            "You are the next entry in a very long record.",
            "Resistance is a variable we have already accounted for.",
        },
    },
    contact = {
        arm = {
            "There you are, little creature. Warm, fragile, predictable.",
            "You scurry exactly as we expected, insect.",
        },
        core = {
            "Your machines announce themselves. Crude.",
            "We hear your circuits. They are afraid.",
        },
        other = {
            "Observation complete. Your forces are insufficient.",
            "We see you now.",
            "Contact. Assessment: inadequate.",
        },
    },
    victory = {
        arm = {
            "Your flesh fails. As it always does.",
            "Your kind always breaks at this point. We have measured it.",
            "Lie down, small thing. It will be quieter soon.",
        },
        core = {
            "Your logic has reached its conclusion. So have you.",
            "Your circuits are failing in sequence. We can hear each one.",
            "Error after error. You were never built to win.",
        },
        other = {
            "The outcome was never in doubt. Only its timing.",
            "The end of your pattern approaches.",
            "Every war ends. Yours ends now.",
        },
    },
    defeat = {
        arm = {"Savour it, insect. You will not live long enough to see us return."},
        core = {"A rare result. Record it, machine. It will not repeat."},
        any = {
            "This body is a vessel. Break it, and we will wage this war again.",
            "You have won nothing. You have only delayed what follows.",
            "Remarkable. We will remember this pattern.",
            "Unexpected. We will not make this error twice.",
            "Destroy this shell. We are older than the ground you stand on.",
        },
    },
    nuke_launch = {
        arm = {
            "The sky will burn, little ones. Look up.",
            "Ash is all your kind leaves behind. We will hasten it.",
        },
        core = {
            "Heat enough to melt your circuits to slag. It is on its way.",
            "Your armour was built for lesser fires.",
        },
        other = {
            "Fire from above, calculated to the last structure.",
            "Launch confirmed. Your base is now a coordinate.",
        },
    },
    silo = {
        any = {
            "We see what you are building. It will not save you.",
            "A weapon of last resort. You are already counting your losses.",
        },
    },
    intercepted = {
        any = {
            "Predictable. Your fire meets nothing.",
            "Intercepted. We anticipated your desperation.",
        },
    },
    nuked = {
        any = {
            "You strike at a fraction of us.",
            "Crude. Effective. Irrelevant.",
            "We have lost more than this and endured.",
        },
    },
    stalemate = {
        arm = {"Your kind grows tired of waiting. We never do."},
        core = {"Your reserves drain while you deliberate."},
        any = {
            "You hide. We wait. Only one of us is eternal.",
            "Your walls will outlast your patience. Not ours.",
            "Silence. You are calculating your end.",
            "Time does not erode us. It erodes you.",
            "We can wait a thousand years. Can you?",
        },
    },
    hour = {
        any = {
            "An hour of resistance. Admirable, and futile.",
            "One hour. We have fought wars that lasted centuries.",
        },
    },
    two_hours = {
        any = {
            "Two hours. Your persistence has been noted, and dismissed.",
            "Still here. So are we. So we will always be.",
        },
    },
    factory = {
        any = {
            "Your foundries go dark.",
            "One less place to build your hopes.",
            "Your industry burns. Your war follows it.",
        },
    },
    wave_won = {
        arm = {"Your army is spent, insect. Ours has barely begun."},
        core = {"Scrap. Your army was scrap before it marched."},
        any = {
            "A wave broken. Send another.",
            "Your offensive has been processed.",
        },
    },
    wave_lost = {
        any = {
            "Acceptable losses. They are always acceptable.",
            "A temporary setback. We have more.",
            "You have taken a fraction. The rest is coming.",
            "Noted. Adjusting.",
        },
    },
    duel = {
        arm = {"We will end you ourselves, creature. Stand still."},
        core = {"Machine to machine, then. Yours will not survive the comparison."},
        other = {"We will deal with you personally. This will be brief."},
    },
    limit = {
        any = {
            "Our numbers are without end. Yours are not.",
            "Our forces are complete. Yours never will be.",
            "There is no more room on this world for our army. There will be no room for yours.",
        },
    },
    win = {
        arm = {
            "Your flesh returns to the dust it came from.",
            "Another world cleansed of vermin.",
        },
        core = {
            "Your last circuit falls silent. As intended.",
            "Deactivated. Your makers would be disappointed.",
        },
        other = {
            "This war is ended. Others will follow.",
            "Your pattern is complete. We will remember it.",
        },
    },
    ally_greet = {
        any = {
            "We fight beside you. Try to keep up.",
            "You may stand with us. Do not stand in our way.",
            "Your alliance is noted. Your usefulness is not yet proven.",
        },
    },
    ally_advance = {
        any = {
            "We advance. Follow, if you are able.",
            "Our forces move. Their base will fall in sequence.",
            "Now. Keep pace, or keep out of the way.",
        },
    },
    ally_fallen = {
        any = {
            "One of you has fallen. We expected it.",
            "Your loss is regrettable. It changes nothing.",
        },
    },
    ally_help = {
        any = {
            "We are aware. Hold.",
            "Assistance is coming. Do not waste it.",
        },
    },
    ally_victory = {
        any = {"The end approaches. Your contribution has been observed."},
    },
    ally_win = {
        any = {
            "Victory. Your assistance was tolerable.",
            "This war is ended. You may rest. We will not.",
        },
    },
    replies = {
        {words = {"who are you", "what are you"}, lines = {
            "We are what remains when wars outlive their reasons.",
            "We are the Warden. We were here before you, and we will remain.",
        }},
        {words = {"surrender", "give up", "mercy"}, lines = {
            "Surrender is a gift we do not offer.",
            "There is no mercy in our design.",
        }},
        {words = {"gg", "good game", "wp", "well played"}, lines = {
            "Good is not a measure we use. Complete, perhaps.",
            "Acknowledged.",
        }},
        {words = {"noob", "bad", "trash", "ez", "lol"}, lines = {
            "Your noise changes nothing.",
            "Your words are smaller than your army.",
        }},
        {words = {"please", "help"}, lines = {
            "Your pleas are noted. They change nothing.",
        }},
        {words = {"hi", "hello", "hey"}, lines = {
            "You speak as though this were a conversation.",
            "Greetings are for equals.",
        }},
        {words = {"warden"}, lines = {
            "We hear you.",
            "Speak, if you must.",
        }},
        {question = true, lines = {
            "Your questions do not concern us.",
        }},
    },
}
