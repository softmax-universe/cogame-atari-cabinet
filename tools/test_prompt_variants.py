"""Complete games through the real bridge with matched prompt wordings."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys

binary = str(Path(sys.argv[1]).resolve())
templates = ["canonical", "plain", "numbered", "questions", "reordered", "heldout-briefing", "heldout-reference"]
roms = ["warlords", "quadrapong", "foozpong"]
completed = 0


def request(process, value):
    process.stdin.write(json.dumps(value) + "\n")
    process.stdin.flush()
    line = process.stdout.readline()
    assert line, process.poll()
    return json.loads(line)


for rom in roms:
    process = subprocess.Popen(
        [binary, rom, "--language"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        for seed in ("17",):
            canonical = None
            direct = []
            for selection, prompt_seed in [
                *((name, 0) for name in templates),
                ("mixed", 4),
            ]:
                selected = templates[prompt_seed] if selection == "mixed" else selection
                observation = request(
                    process,
                    {
                        "kind": "reset",
                        "seed": seed,
                        "players": 4,
                        "promptVariant": selection,
                        "promptSeed": prompt_seed,
                        "split": "validation",
                    },
                )
                transcript = []
                systems = set()
                while observation["kind"] == "decision":
                    view = observation["semantic_view"]
                    names = ["guard", "aim", "camp", "chase"]
                    if view["rules"]["catch_enabled"]:
                        names.insert(3, "catch")
                    assert observation["action_schema"]["properties"]["stance"]["enum"] == names
                    menu = "|".join(json.dumps(name) for name in names)
                    assert '{"stance":' + menu + ",   // REQUIRED" in observation["messages"][0]["content"]
                    metadata = view.pop("prompt_template")
                    assert metadata["bank"] == "atari-cabinet-rules-v2"
                    assert (
                        metadata["selection"],
                        metadata["seed"],
                        metadata["variant"],
                    ) == (selection, prompt_seed, selected)
                    messages = observation["messages"]
                    assert [m["role"] for m in messages] == ["system", "user"]
                    for message in messages:
                        assert (
                            metadata[message["role"] + "_sha256"].lower()
                            == hashlib.sha256(message["content"].encode()).hexdigest()
                        )
                    systems.add(messages[0]["content"])
                    assert observation["inference_mode"] == "text_action"
                    assert json.loads(messages[1]["content"]) == view
                    assert view["rom"] == rom
                    assert len(view["rivals"]) == 3
                    assert len(view["balls"]) == 2
                    assert "seed" not in view and "perm" not in view
                    assert (
                        view["you"]["alias"]
                        == ["RED", "BLUE", "GREEN", "YELLOW"][
                            observation["engine_seat"]
                        ]
                    )
                    seat = observation["seat"]
                    for other in range(4):
                        if other != seat:
                            assert f"PRIVATE-{other}" not in messages[1]["content"]
                            assert f"SPECTATOR-{other}" not in messages[1]["content"]
                    action = json.loads(
                        request(process, {"kind": "teacher"})["response"]
                    )
                    assert set(action) == {
                        "stance",
                        "target_ball",
                        "aim_at",
                        "post",
                        "lead_ticks",
                        "aggression",
                        "say",
                        "note",
                    }
                    action["note"] = f"PRIVATE-{seat}"
                    action["say"] = f"SPECTATOR-{seat}"
                    transcript.append((view, messages[1], action))
                    result = request(
                        process,
                        {
                            "kind": "step",
                            "decision_id": observation["decision_id"],
                            "response": json.dumps(action),
                        },
                    )
                    assert result["kind"] == "accepted" and result["action"] == action
                    observation = result["observation"]
                    assert len(transcript) <= 96
                assert observation["kind"] == "terminal" and 0 < len(transcript) <= 96
                assert len(systems) == 1
                system = systems.pop()
                outcome = transcript, observation
                if selection == "canonical":
                    canonical = outcome
                    mechanics = system[
                        system.index("Coordinates are units") : system.index(
                            "YOU CAN SEE THE WHOLE SCREEN"
                        )
                    ]
                    schema = system[system.index("Reply with a single JSON object") :]
                else:
                    assert outcome == canonical, (
                        "Wording changed private state, actions, or outcome"
                    )
                assert mechanics in system and schema in system
                if selection == "mixed":
                    assert system == direct[prompt_seed]
                else:
                    direct.append(system)
                completed += 1
            assert len(set(direct)) == 7
    finally:
        process.stdin.close()
        process.stdout.close()
        assert process.wait(timeout=5) == 0
    for invalid in (
        {"promptVariant": "heldout-briefing"},
        {"promptVariant": "heldout-reference"},
        {"promptVariant": "mixed"},
        {"promptVariant": "unknown"},
        {"promptVariant": 1},
        {"promptVariant": "mixed", "promptSeed": -1},
        {"promptVariant": "mixed", "promptSeed": True},
        {"promptVariant": "mixed", "promptSeed": 1.5},
    ):
        result = subprocess.run(
            [binary, rom, "--language"],
            input=json.dumps({"kind": "reset", "seed": "17", "players": 4} | invalid)
            + "\n",
            text=True,
            capture_output=True,
            timeout=10,
        )
        assert result.returncode != 0 and not result.stdout

print(json.dumps({"complete_language_games": completed}))
