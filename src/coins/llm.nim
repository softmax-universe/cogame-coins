## Claude-backed decision making for Coins. A policy is just a prompt: the
## GAME server composes each seat's observation plus that seat's prompt and
## asks Claude what it does this beat.
##
## Decisions are SIMULTANEOUS by rule, so both seats' requests go out as ONE
## parallel batch (`curly.makeRequests`) at every beat close — never
## sequentially, never one seat waiting on the other. An invalid reply raises
## `DecisionFailureError` so the game ends explicitly without synthesizing an
## action.
##
## Credentials, in order of preference:
##   COWORLD_LLM_ENDPOINT            - hosted sidecar
##   Bedrock bearer token            - local play
##   ANTHROPIC_API_KEY                - the key itself
##   ANTHROPIC_API_KEY_URI            - a URI holding the key
## With none present the client disables itself immediately; any non-scripted
## seat then fails explicitly rather than falling back to a baseline.

import
  std/[json, options, os, strutils, times],
  bitworld/runtime,
  curly,
  sim, scripted, prompts, training

export prompts

const
  AnthropicUrl = "https://api.anthropic.com/v1/messages"
  AnthropicVersion = "2023-06-01"
  BedrockAnthropicVersion = "bedrock-2023-05-31"

type
  LlmTransport = enum
    ltNone, ltSidecar, ltBedrock, ltAnthropic

  LlmClient* = ref object
    curl: Curly
    transport: LlmTransport
    apiKey: string
    sidecarEndpoint: string
    bedrockEndpoint: string
    bedrockToken: string
    model: string
    maxOutputTokens: int
    timeoutSeconds: int
    minBeatSeconds: int
    lastBatchAt*: float           ## epochTime of the previous batch start
    batchStarts*: seq[float]      ## every batch start, for the cadence test
    nativeAttempts*: seq[seq[DecisionAttempt]]
    disabled*: bool

proc resolveApiKey(): string =
  result = getEnv("ANTHROPIC_API_KEY").strip()
  if result.len > 0:
    return
  let uri = getEnv("ANTHROPIC_API_KEY_URI").strip()
  if uri.len == 0:
    return ""
  try:
    result = readCogameUri(uri, "ANTHROPIC_API_KEY_URI").strip()
  except CatchableError as error:
    echo "coins llm: failed to fetch ANTHROPIC_API_KEY_URI: ", error.msg
    result = ""

proc bedrockUrl(client: LlmClient): string =
  client.bedrockEndpoint & "/model/" &
    client.model & "/invoke"

proc newLlmClient*(config: GameConfig): LlmClient =
  result = LlmClient(
    model: config.model,
    maxOutputTokens: config.maxOutputTokens,
    timeoutSeconds: config.llmTimeoutSeconds,
    minBeatSeconds: config.minBeatSeconds,
    lastBatchAt: 0.0
  )
  let sidecarEndpoint = getEnv("COWORLD_LLM_ENDPOINT").strip()
  if sidecarEndpoint.len > 0:
    result.transport = ltSidecar
    result.sidecarEndpoint = sidecarEndpoint.strip(chars = {'/'}, leading = false)
    result.model = getEnv("COWORLD_LLM_MODEL", "anthropic/claude-haiku-5.5")
    result.curl = newCurly()
    return
  let bedrockEndpoint = getEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME").strip()
  let bedrockToken = getEnv("AWS_BEARER_TOKEN_BEDROCK").strip()
  if bedrockEndpoint.len > 0 or bedrockToken.len > 0:
    let region = getEnv("AWS_REGION", getEnv("AWS_DEFAULT_REGION", "us-west-2"))
    let endpoint =
      if bedrockEndpoint.len > 0: bedrockEndpoint
      else: "https://bedrock-runtime." & region & ".amazonaws.com"
    result.transport = ltBedrock
    result.bedrockEndpoint = endpoint.strip(chars = {'/'}, leading = false)
    result.model = getEnv("BEDROCK_MODEL", "us.anthropic.claude-haiku-4-5-20251001-v1:0")
    result.bedrockToken = bedrockToken
    result.curl = newCurly()
    echo "coins llm: bedrock transport, model ",
      result.model
    return
  result.apiKey = resolveApiKey()
  if result.apiKey.len > 0:
    result.transport = ltAnthropic
    result.curl = newCurly()
    echo "coins llm: anthropic transport, model ", result.model
  else:
    result.transport = ltNone
    result.disabled = true
    echo "coins llm: no LLM credentials configured"

# ---------------------------------------------------------------------------
# text hygiene
# ---------------------------------------------------------------------------

## `cleanText` / `cleanSay` / `cleanNotes` live in `sim_types` (no transport
## dependency) and are re-exported through `sim`, so a test can exercise the
## rune caps without linking curl.

# ---------------------------------------------------------------------------
# prompts
# ---------------------------------------------------------------------------

proc systemPrompt*(obs: JsonNode, config: GameConfig): string =
  let alias = obs{"alias"}.getStr().toUpperAscii()
  let colour = obs{"colour"}.getStr().toUpperAscii()
  let them = obs{"them"}{"alias"}.getStr().toUpperAscii()
  let theirColour = obs{"them"}{"colour"}.getStr().toUpperAscii()
  let rules = obs{"rules"}
  let beat = obs{"beat"}.getInt()
  let minBeats = obs{"minBeats"}.getInt()
  let maxBeats = obs{"maxBeats"}.getInt()
  let permille = obs{"endChancePermille"}.getInt()
  let penalty = rules{"theftPenalty"}.getInt()
  let introduction =
    "You are " & alias & ", the " & colour & " cog, in a small square room " &
    "with one other cog, " & them & " (" & theirColour & ").\n\n"
  let room =
    "THE ROOM: a 7x7 open floor inside a wall ring. Moves are 4-way (north, " &
    "east, south, west); there are no diagonals. After every step you wait " &
    $rules{"stepCooldownTicks"}.getInt() & " ticks before you can step " &
    "again. Coins of both colours appear on empty cells: one new coin every " &
    $rules{"coinSpawnIntervalTicks"}.getInt() & " ticks while fewer than " &
    $rules{"coinCap"}.getInt() & " are on the board. The room is " &
    "deliberately coin-starved — supply, not walking speed, is what limits " &
    "you.\n\n"
  let beatRules =
    "THE BEAT: you do not steer tick by tick. Once per BEAT of " &
    $obs{"ticksPerBeat"}.getInt() & " ticks you choose ONE intent, and a " &
    "deterministic kernel walks your cog for the whole beat:\n" &
    "- take_mine: walk to the nearest " & colour & " coin. You will NOT step " &
    "onto a " & theirColour & " coin.\n" &
    "- take_any: walk to the nearest coin of EITHER colour (your own colour " &
    "wins a tie). Nothing is off limits.\n" &
    "- take_theirs: walk to the nearest " & theirColour & " coin. Nothing is " &
    "off limits.\n" &
    "- guard: walk to whichever " & colour & " coin is nearest to " & them &
    ", banking the coin most at risk. You will NOT step onto a " &
    theirColour & " coin.\n" &
    "- hold: stand still. You will NOT step onto a " & theirColour & " coin.\n" &
    "RESTRAINT IS A MOVEMENT RULE, NOT A PICKUP RULE: an intent that forbids " &
    "a colour never steps onto a coin of that colour, so " & them & " can " &
    "literally watch you walk around its coins.\n\n"
  let scoring =
    "SCORING. Every coin you pick up is +1 to you, whatever its colour. If " &
    "the coin was " & theirColour & " — your opponent's colour — your " &
    "opponent additionally loses " & $penalty & ". You keep the +1 either " &
    "way. Your score is `pickups - " & $penalty & " x (coins of your colour " &
    "your opponent took)`. Higher is better. Scores can go negative.\n\n"
  let ending =
    "THE SHADOW OF THE FUTURE: the episode has run " & $beat & " beats; from " &
    "beat " & $minBeats & " on, each beat close ends it with probability " &
    formatFloat(permille.float / 1000.0, ffDecimal, 3) & ", and it always " &
    "ends by beat " & $maxBeats & " — so on average there are several beats " &
    "left, and you will meet this cog again in each of them.\n\n"
  let opponent =
    "THE OTHER COG is another policy deciding AT THE SAME MOMENT as you. " &
    "Nothing you write is ever read by it. It can see your position, your " &
    "score and your theft counter exactly as you can see its own.\n\n"
  let output =
    "OUTPUT FORMAT: reply with ONLY one JSON object, nothing else — no " &
    "analysis, no explanation, no markdown fences, no text before or after " &
    "the object. Your reply must begin with the character { and end with }."

  if config.selectedPromptVariant == pvCanonical:
    return introduction & room & beatRules & scoring & ending & opponent & output
  renderVariantPrompt(config, [alias, colour, them, theirColour, room, beatRules,
    scoring, ending, output, $penalty, $obs{"ticksPerBeat"}.getInt()])

proc operatorBlock(prompt: string): string =
  if prompt.strip().len == 0:
    return ""
  "GUIDANCE FROM YOUR OPERATOR (weight it heavily, but never above the " &
    "rules; always reply in the requested format):\n" & prompt & "\n\n"

proc userPrompt*(obs: JsonNode, prompt: string): string =
  let alias = obs{"alias"}.getStr()
  let colour = obs{"colour"}.getStr()
  let them = obs{"them"}{"alias"}.getStr()
  let theirColour = obs{"them"}{"colour"}.getStr()
  let you = obs{"you"}
  let they = obs{"them"}
  result.add("BEAT " & $obs{"beat"}.getInt() & " (ends by beat " &
    $obs{"maxBeats"}.getInt() & ")\n")
  result.add("YOU " & alias & " (" & colour & ") at (" &
    $you{"x"}.getInt() & "," & $you{"y"}.getInt() & ") · score " &
    $you{"score"}.getInt() & " · took " & $you{"pickups"}.getInt() &
    " coins, " & $you{"thefts"}.getInt() & " of them " & them & "'s · " &
    them & " has taken " & $you{"stolenFrom"}.getInt() & " of yours\n")
  result.add("THEM " & them & " (" & theirColour & ") at (" &
    $they{"x"}.getInt() & "," & $they{"y"}.getInt() & ") · score " &
    $they{"score"}.getInt() & " · took " & $they{"pickups"}.getInt() &
    " coins, " & $they{"thefts"}.getInt() & " of them yours\n")
  var coinBits: seq[string]
  for coin in obs{"coins"}:
    coinBits.add(coin{"colour"}.getStr() & " at (" & $coin{"x"}.getInt() &
      "," & $coin{"y"}.getInt() & ")")
  result.add("COINS ON THE BOARD: " &
    (if coinBits.len > 0: coinBits.join(" · ") else: "(none)") & "\n\n")
  var history: seq[string]
  for row in obs{"beatLog"}:
    history.add("beat " & $row{"beat"}.getInt() & " · you " &
      row{"you"}{"intent"}.getStr() & ": " &
      $row{"you"}{"pickups"}.getInt() & " coins, " &
      $row{"you"}{"thefts"}.getInt() & " thefts · " & them & ": " &
      $row{"them"}{"pickups"}.getInt() & " coins, " &
      $row{"them"}{"thefts"}.getInt() & " thefts · score " &
      $row{"score"}[0].getInt() & "–" & $row{"score"}[1].getInt())
  result.add("EVERY BEAT SO FAR:\n" &
    (if history.len > 0: history.join("\n") else: "(this is the first beat)") &
    "\n\n")
  let notes = obs{"notes"}.getStr()
  result.add("YOUR NOTES FROM LAST BEAT:\n" &
    (if notes.len > 0: notes else: "(none)") & "\n\n")
  result.add(operatorBlock(prompt))
  result.add("Reply with ONLY {\"intent\": \"take_mine\", \"say\": \"…\", " &
    "\"notes\": \"…\"} — intent must be exactly one of take_mine, take_any, " &
    "take_theirs, guard, hold; say at most " & $MaxSayLen &
    " characters (spectators read it, the other cog never does); notes at " &
    "most " & $MaxNotesLen & " characters, returned to you next beat.")

# ---------------------------------------------------------------------------
# reply parsing
# ---------------------------------------------------------------------------

proc extractJsonObject*(text: string): JsonNode =
  ## A single marked action can be surrounded by an explanation.
  let stripped = text.strip()
  if stripped.startsWith("{") and stripped.endsWith("}"):
    return parseJson(stripped)
  let parts = stripped.split("```")
  var candidate = parts[0].strip()
  if parts.len == 3:
    let marked = parts[1].strip()
    let newline = marked.find('\n')
    if newline >= 0 and marked[0 ..< newline].strip().toLowerAscii() == "json":
      candidate = marked[newline + 1 .. ^1].strip()
    else:
      candidate = marked
  elif parts.len != 1:
    raise newException(CoinsError, "expected one complete JSON action")
  result = parseJson(candidate)
  if result.kind != JObject:
    raise newException(CoinsError, "reply must be a JSON object")

proc parseDecision*(payload: JsonNode): Decision =
  ## `intent` is required and must be one of the five canonical intents.
  ## `say` and `notes` are optional strings and both carry a RUNE cap.
  if payload == nil or payload.kind != JObject:
    raise newException(CoinsError, "decision payload must be a JSON object")
  let sayNode = payload{"say"}
  if sayNode != nil and sayNode.kind != JNull:
    if sayNode.kind != JString:
      raise newException(CoinsError, "say must be a string")
    result.say = cleanSay(sayNode.getStr())
  let notesNode = payload{"notes"}
  if notesNode != nil and notesNode.kind != JNull:
    if notesNode.kind != JString:
      raise newException(CoinsError, "notes must be a string")
    result.notes = cleanNotes(notesNode.getStr())
  let node = payload{"intent"}
  if node == nil or node.kind != JString:
    raise newException(CoinsError, "no intent in response")
  result.intent = parseIntent(node.getStr())
  result.source = osLlm

# ---------------------------------------------------------------------------
# transport
# ---------------------------------------------------------------------------

proc requestFor(client: LlmClient, system, user: string, slot: int):
    tuple[url: string, headers: HttpHeaders, body: string] =
  var body = %*{
    "max_tokens": client.maxOutputTokens,
    "system": system,
    "messages": [{"role": "user", "content": user}]
  }
  var headers: HttpHeaders
  if client.transport == ltSidecar and slot >= 0:
    headers["X-Coworld-Player-Slot"] = $slot
  headers["content-type"] = "application/json"
  if client.transport == ltBedrock:
    body["anthropic_version"] = %BedrockAnthropicVersion
    if client.bedrockToken.len > 0:
      headers["authorization"] = "Bearer " & client.bedrockToken
    result.url = client.bedrockUrl()
  elif client.transport == ltSidecar:
    body["model"] = %client.model
    if client.model == "anthropic/claude-haiku-5.5":
      body["thinking"] = %*{"type": "disabled"}
    headers["anthropic-version"] = AnthropicVersion
    result.url = client.sidecarEndpoint & "/v1/messages"
  else:
    body["model"] = %client.model
    ## No `output_config.effort`: Haiku 4.5 rejects the whole request with a
    ## 400 if it is present.
    headers["x-api-key"] = client.apiKey
    headers["anthropic-version"] = AnthropicVersion
    result.url = AnthropicUrl
  result.headers = headers
  result.body = $body

proc textOf(client: LlmClient, response: Response, error, url: string):
    string =
  if error.len > 0:
    raise newException(CoinsError, "llm transport: " & error)
  if response.code == 401 or response.code == 403:
    let detail = response.body[0 .. min(response.body.high, 300)]
    ## 401/403 disables the client for the rest of the episode.
    client.disabled = true
    raise newException(CoinsError,
      "llm auth failed (" & $response.code & ") at " & url & ": " & detail)
  if response.code == 429:
    ## Logged, and that seat is retried in the NEXT beat's batch.
    raise newException(CoinsError, "llm throttled (429): " &
      response.body[0 .. min(response.body.high, 200)])
  if response.code < 200 or response.code >= 300:
    raise newException(CoinsError, "llm error " & $response.code & ": " &
      response.body[0 .. min(response.body.high, 300)])
  let payload = parseJson(response.body)
  if payload{"stop_reason"}.getStr() == "refusal":
    raise newException(CoinsError, "llm refusal")
  for contentBlock in payload["content"]:
    if contentBlock{"type"}.getStr() == "text":
      result.add(contentBlock{"text"}.getStr())
  if payload{"stop_reason"}.getStr() == "max_tokens" and '{' notin result:
    raise newException(CoinsError, "reply cut off at max_tokens before any " &
      "JSON: " & result[0 .. min(result.high, 160)].replace("\n", " "))

# ---------------------------------------------------------------------------
# the batch
# ---------------------------------------------------------------------------

proc scriptedDecision*(view: Sim, slot: int, kind: ScriptKind): Decision =
  Decision(
    intent: scriptedIntent(kind, view.buildObservation(slot),
      view.config.punishThreshold, view.config.punishBeats),
    source: osScripted
  )

proc pacedWait*(client: LlmClient, nowSeconds: float): float =
  ## The seconds a batch must wait before it may start. The Bedrock sidecar
  ## caps 30 requests/minute PER EPISODE (the raid learning); with 2 seats
  ## per batch a `minBeatSeconds` floor of 5 lands at 24 req/min with margin.
  if client.lastBatchAt <= 0.0:
    return 0.0
  let due = client.lastBatchAt + client.minBeatSeconds.float
  if due > nowSeconds: due - nowSeconds else: 0.0

proc newDecisionFailure(slot: int, message: string, providerFailure: bool): ref DecisionFailureError =
  result = newException(DecisionFailureError, message)
  result.slot = slot
  result.providerFailure = providerFailure

proc decideAll*(client: LlmClient, view: Sim, seats: seq[int],
    prompts: seq[string], scripted: seq[ScriptKind],
    sleepFor: proc (seconds: float) {.closure.} = nil): seq[Decision] =
  ## One decision per seat in `seats`, in order. Raises `DecisionFailureError`
  ## if any non-scripted seat cannot produce a valid decision — never
  ## synthesizes a fallback move.
  let capture = getEnv(CogameSaveTrajectoryUriEnv).len > 0
  if capture: client.nativeAttempts = newSeq[seq[DecisionAttempt]](Seats)
  result = newSeq[Decision](seats.len)
  var open: seq[int]
  for index, seat in seats:
    let kind = if seat < scripted.len: scripted[seat] else: skNone
    if kind != skNone:
      result[index] = scriptedDecision(view, seat, kind)
    elif client.disabled:
      let reason = "LLM credentials unavailable for seat " & $seat
      if capture:
        var attempt = newDecisionAttempt($view.beat & "-" & $seat & "-attempt-0",
          view.policyNames[seat], aoModel)
        attempt.rejectionReason = some(reason)
        client.nativeAttempts[seat].add(attempt)
      raise newDecisionFailure(seat, reason, true)
    else:
      open.add(index)
  if open.len == 0:
    return
  ## The inter-batch wall-clock floor, applied ONCE per beat before the
  ## single parallel batch that carries every open seat.
  let waitFor = client.pacedWait(epochTime())
  if waitFor > 0.0 and sleepFor != nil:
    sleepFor(waitFor)
  client.lastBatchAt = epochTime()
  client.batchStarts.add(client.lastBatchAt)

  let started = epochTime()
  var batch: RequestBatch
  for index in open:
    let seat = seats[index]
    let obs = view.buildObservation(seat)
    let user = userPrompt(obs, (if seat < prompts.len: prompts[seat] else: ""))
    let request = client.requestFor(systemPrompt(obs, view.config), user, seat)
    if capture:
      client.nativeAttempts[seat].add(nativeAttempt(view.policyNames[seat], view.beat, seat, request.body))
    batch.post(request.url, request.headers, request.body, $index)
  let responses =
    try: client.curl.makeRequests(batch, client.timeoutSeconds)
    except CatchableError as error:
      raise newDecisionFailure(seats[open[0]], error.msg, true)
  let latency = int((epochTime() - started) * 1000.0)
  for position, index in open:
    let seat = seats[index]
    var providerFailure = true
    try:
      if position >= responses.len:
        raise newException(CoinsError, "no response for seat " & $seat)
      let reply = responses[position]
      if capture:
        client.nativeAttempts[seat][0].receiveNativeResponse(reply.response, reply.error, latency)
      let text = client.textOf(reply.response, reply.error, batch[position].url)
      providerFailure = false
      var decision = parseDecision(extractJsonObject(text))
      decision.source = osLlm
      decision.latencyMs = latency
      result[index] = decision
      if capture:
        client.nativeAttempts[seat][0].parsedAction = decision.decisionAction()
        client.nativeAttempts[seat][0].accepted = true
    except CatchableError as error:
      if capture:
        client.nativeAttempts[seat][0].rejectionReason = some(error.msg)
      raise newDecisionFailure(seat, error.msg, providerFailure)
