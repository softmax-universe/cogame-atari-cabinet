## Headless Atari Cabinet games for Metta post-training.
## Reuses the hosted view, stance parser, autopilot, and simulator.

import std/[hashes, json, os, strutils]
import sim, decide, stances, baselines, control, numeric_codec, prompts

const NumericSystemPrompt = "Play one Atari Cabinet seat. Reply with a JSON object containing \"stance\" " &
  "($1). Example: {\"stance\":\"guard\"}. " &
  "Optional fields use fixed defaults when omitted: \"target_ball\":\"any\", " &
  "\"aim_at\":\"none\", \"post\":0, \"lead_ticks\":12, \"aggression\":0.8. " &
  "You see the public board but no other player's private stance."

var
  game: SimServer
  engine: DecisionEngine
  decisionId: int
  actingSeat: int
  rom = "warlords"
  languageMode = false
  selection: PromptSelection

proc activeSeats(): seq[int] =
  for seat in 0 ..< CabinetCount:
    if not game.cabinets[game.cabinetOfSeat(seat)].isOut:
      result.add(seat)

proc stanceJson(stance: CabinetStance): JsonNode =
  %*{
    "stance": $stance.stance,
    "target_ball": (if stance.targetBall < 0: "any" else: ballId(stance.targetBall)),
    "aim_at": (if stance.aimAt < 0: "none" else: aliasOfCabinet(stance.aimAt)),
    "post": stance.postCu(), "lead_ticks": stance.leadTicks,
    "aggression": stance.aggressionFraction(),
    "note": stance.note, "say": stance.say,
  }

proc currentDecision(): JsonNode =
  let turn = game.gameTicksElapsed() div game.config.turnTicks
  result = %*{
    "kind": "decision", "game": "atari-cabinet", "decision_id": decisionId,
    "seat": actingSeat, "engine_seat": game.cabinetOfSeat(actingSeat), "turn": turn,
    "semantic_view": parseJson(engine.seatViewJson(game, actingSeat, turn)),
    "inbox": [], "speech_messages": [], "typed_question": newJNull(),
    "messages": [
      {"role": "system", "content": (if languageMode: selection.systemPrompt(game.config.catchEnabled) else: NumericSystemPrompt % [stanceMenu(game.config.catchEnabled)])},
      {"role": "user", "content": engine.seatViewJson(game, actingSeat, turn)},
    ],
    "action_schema": {
      "type": "object",
      "additionalProperties": false,
      "required": ["stance"],
      "properties": {
        "stance": {"enum": legalStanceNames(game.config.catchEnabled)},
        "target_ball": {"type": "string"},
        "aim_at": {"type": "string"},
        "post": {"type": "number", "minimum": -43, "maximum": 43},
        "lead_ticks": {"type": "integer", "minimum": 0, "maximum": 48},
        "aggression": {"type": "number", "minimum": 0, "maximum": 1},
      },
    },
  }

  if languageMode:
    result["inference_mode"] = %"text_action"
    result["semantic_view"]["prompt_template"] = selection.promptMetadata(
      result["messages"][0]["content"].getStr(), result["messages"][1]["content"].getStr())
    result["action_schema"]["properties"]["note"] = %*{"type": "string", "maxLength": 160}
    result["action_schema"]["properties"]["say"] = %*{"type": "string", "maxLength": 48}

proc reset(command: JsonNode): JsonNode =
  if command["players"].getInt() != CabinetCount:
    raise newException(ValueError, "Atari Cabinet has exactly four seats")
  selection = promptSelection(command)
  if selection.selectedVariant in {pvHeldoutBriefing, pvHeldoutReference} and
      (not command.hasKey("split") or command["split"].getStr() != "validation"):
    raise newException(ValueError, "held-out prompt variants are evaluation-only")
  if not languageMode and selection.variant != pvCanonical:
    raise newException(ValueError, "prompt variants require --language")
  var config = defaultGameConfig()
  config.update($(%*{
    "rom": rom,
    "seed": int(hash(command["seed"].getStr()) and hash(high(int))),
    "num_agents": CabinetCount, "minPlayers": CabinetCount,
    "startWaitTicks": 1,
  }))
  game = initSimServer(config)
  game.gameEventLoggingEnabled = false
  for seat in 0 ..< CabinetCount:
    discard game.addPlayer("P" & $(seat + 1), seat, "", trusted = true)
  while game.phase == Lobby:
    game.step([NeutralCommand, NeutralCommand, NeutralCommand, NeutralCommand])
  engine = DecisionEngine(
    stances: newSeq[CabinetStance](CabinetCount),
    haveStance: newSeq[bool](CabinetCount))
  for seat in 0 ..< CabinetCount:
    engine.stances[seat] = defaultStance()
  decisionId = 0
  actingSeat = activeSeats()[0]
  currentDecision()

proc teacher(): JsonNode =
  let cabinet = game.cabinetOfSeat(actingSeat)
  let turn = game.gameTicksElapsed() div game.config.turnTicks
  let stance = game.baselineStance(cabinet, blBulwark, turn)
  if languageMode:
    return %*{"response": $stanceJson(stance)}
  let action = decodeActions(parseJson(engine.seatViewJson(game, actingSeat, turn)), encodeStance(stance))
  action.delete("note")
  action.delete("say")
  %*{"response": $action}

proc step(command: JsonNode): JsonNode =
  if command["decision_id"].getInt() != decisionId:
    return %*{"kind": "rejected", "reason": "stale decision"}
  let cabinet = game.cabinetOfSeat(actingSeat)
  var cabinetOut: array[CabinetCount, bool]
  var ballLive: seq[bool]
  for k in 0 ..< CabinetCount:
    cabinetOut[k] = game.cabinets[k].isOut
  for ball in game.balls:
    ballLive.add(ball.state == bsLive)
  var stance: CabinetStance
  try:
    stance = parseCabinetStance(extractJsonObject(command["response"].getStr()),
      cabinet, cabinetOut, ballLive, game.config.catchEnabled)
  except JsonParsingError, StanceError:
    return %*{"kind": "rejected", "reason": getCurrentExceptionMsg()}
  let violation = stance.validateStance(cabinet, cabinetOut, ballLive)
  if violation.len > 0:
    return %*{"kind": "rejected", "reason": violation}
  engine.stances[actingSeat] = stance
  engine.haveStance[actingSeat] = true
  let action = stanceJson(stance)
  var nextSeat = CabinetCount
  for seat in activeSeats():
    if seat > actingSeat:
      nextSeat = seat
      break
  if nextSeat < CabinetCount:
    actingSeat = nextSeat
  else:
    var commands = newSeq[uint8](CabinetCount)
    for tick in 0 ..< game.config.turnTicks:
      for seat in 0 ..< CabinetCount:
        let k = game.cabinetOfSeat(seat)
        commands[seat] = game.paddleCommand(k, engine.stances[seat])
      game.step(commands)
      if game.phase != Playing:
        break
    if game.phase == Playing:
      actingSeat = activeSeats()[0]
  inc decisionId
  if game.phase != Playing:
    var scores = newJObject()
    for seat in 0 ..< CabinetCount:
      scores[$seat] = %game.scoreOf(game.cabinetOfSeat(seat))
    return %*{"kind": "accepted", "action": action,
      "observation": {"kind": "terminal", "scores": scores}}
  %*{"kind": "accepted", "action": action,
    "observation": currentDecision()}

when isMainModule:
  if paramCount() > 2:
    raise newException(ValueError, "Pass a ROM and optional --language")
  if paramCount() >= 1:
    rom = paramStr(1)
  if paramCount() == 2:
    doAssert paramStr(2) == "--language"
    languageMode = true
  if rom notin ["warlords", "quadrapong", "foozpong"]:
    raise newException(ValueError, "ROM must be warlords, quadrapong, or foozpong")
  for line in stdin.lines:
    let command = parseJson(line)
    let response = case command["kind"].getStr()
      of "reset": reset(command)
      of "teacher": teacher()
      of "encode":
        doAssert not languageMode
        numericEncoding(parseJson(engine.seatViewJson(game, actingSeat,
          game.gameTicksElapsed() div game.config.turnTicks)), decisionId)
      of "decode":
        doAssert not languageMode
        %*{"response": $decodeActions(parseJson(engine.seatViewJson(game,
          actingSeat, game.gameTicksElapsed() div game.config.turnTicks)), command["actions"])}
      of "step": step(command)
      else: raise newException(ValueError, "Unknown bridge command")
    stdout.writeLine($response)
    stdout.flushFile()
