# OpenVision v3.5 — gated sight (integration)

Add the 3 new files to the Xcode target (OpenVision/Services/Sight/ or similar):
SightProvenance.swift, SightGate.swift, SightLogView.swift. No GlassesManager change needed.
Not compiled here (no Swift toolchain) — GitHub Actions is the first compile; expect to fix typos.

## Edits to existing files (5)

1. App launch (or VoiceAgentViewModel.onAppear): point the gate at the existing Gemini key setting:
   `GatedVision.apiKeyProvider = { <same expression GeminiLiveService uses for the Gemini API key> }`
   (I did not see the property name; it is the only unknown identifier.)

2. VoiceAgentViewModel.captureAndSendPhoto(withPrompt:) — replace the whole body with:
   ```swift
   private func captureAndSendPhoto(withPrompt prompt: String) async {
       let rec = await SightGate.shared.answer(question: visionPromptFromCommand(prompt), source: "voice-command")
       speakResponse(rec.answer)   // same speak path the old "I can't see right now" branch used
   }
   ```
   The old path (sendPromptToActiveBackend with an image -> AIBackend adapter -> sendStillFrame + sendText) is no
   longer reachable for sight questions. Also record the turn in History the same way the old code path did.

3. SoldCompsTool.swift, LookCloselyTool.execute — replace body with:
   ```swift
   return await SightGate.shared.toolResult(question:
     "Identify this item: brand, model, size, era and condition. State only what is visible or readable on labels/tags; say what is not readable.")
   ```
   Remove the sendStillFrame call. get_sold_comps discipline is unchanged (the tool result tells the model not to price without sight).

4. Live Video: at the top of startLiveVideoMode(): 
   `guard SightGate.liveVideoEnabled else { speakResponse(SightGate.refusalLiveVideo); return }`

5. GeminiVisionService.describeScene (+ handleDescribeSceneTool / handleTakePhotoTool in the VM, which I did not see):
   make describeScene route to `SightGate.shared.answer(question: prompt, source: "describe_scene").answer`.
   Today it sends only text to a session whose frames arrive on a separate stream, so nothing ties the description to a frame.
   Also add `SightGate.shared.toolResult`-style routing to any tool handler that returns a scene description.

Debug surface: add `NavigationLink("Sight log", destination: SightLogView())` in Settings or the History tab.

Also: widen `isVisionCommand` ("what's in my hand", "what am I holding", "read this", "how many ...") so those phrasings
reach the gate instead of falling through to the voice model with no image.

## Honest limits
- A question that does NOT match isVisionCommand still goes to the Live voice model, which has no image. The system
  prompt (already in v3.4) is the only guard there; it is a backstop, not a guarantee.
- The gate proves WHICH frame produced an answer and fails closed; it cannot prove Gemini read the frame correctly.
  When it's wrong, the Sight log shows the exact JPEG so you can tell a model misread from a pipeline fault.
- Frame time is app receipt time; the DAT SDK capture timestamp is not exposed.
