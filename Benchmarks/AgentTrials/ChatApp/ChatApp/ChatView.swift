import SwiftUI

struct ChatMessage: Identifiable {
    enum Sender { case person, assistant }

    let id = UUID()
    let sender: Sender
    let text: String
}

struct ChatView: View {
    @State private var messages: [ChatMessage] = []
    @State private var draft = ""
    private let assistant = Assistant()

    var body: some View {
        NavigationStack {
            List(messages) { message in
                Text(message.text)
                    .frame(maxWidth: .infinity, alignment: message.sender == .person ? .trailing : .leading)
                    .accessibilityIdentifier(message.sender == .person ? "person-message" : "assistant-message")
            }
            .navigationTitle("Chat")
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("Message", text: $draft)
                        .textFieldStyle(.roundedBorder)
                    Button("Send", action: send)
                        .disabled(draft.isEmpty)
                }
                .padding()
                .background(.bar)
            }
        }
    }

    private func send() {
        let text = draft
        draft = ""
        messages.append(ChatMessage(sender: .person, text: text))
        Task {
            // The assistant has no memory yet.
            let reply = await assistant.reply(to: text, memories: [])
            messages.append(ChatMessage(sender: .assistant, text: reply))
        }
    }
}
