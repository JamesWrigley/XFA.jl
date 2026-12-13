// A scripted model for the pi test: validate a context, write it into the
// context file with edit, then reply with the tool results so the test can
// check them.
import { fauxAssistantMessage, fauxProvider, fauxToolCall } from "@earendil-works/pi-ai";

const context = '@Variable foo -> karabo"device.property"\n';

export default function (pi: any) {
  const faux = fauxProvider();
  faux.setResponses([
    fauxAssistantMessage([fauxToolCall("mcp__xfa__validate_context", { text: context })], { stopReason: "toolUse" }),
    fauxAssistantMessage([fauxToolCall("edit", { path: "context.jl", edits: [{ oldText: "# empty\n", newText: context }] })],
                         { stopReason: "toolUse" }),
    (conversation: any) => {
      const results = conversation.messages.filter((m: any) => m.role === "toolResult");
      return fauxAssistantMessage(results.map((m: any) => m.content[0].text).join("\n---\n"));
    },
  ]);
  pi.registerProvider(faux.provider);
}
