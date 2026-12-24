import Foundation
import Testing
@testable import MumboCore

@Suite("Control-plane messaging DTOs and SSE parsing")
struct MessagesTests {
    @Test("Decodes paginated MessageListResponse with read_cursor")
    func decodesMessageListResponse() throws {
        let json = """
        {
          "messages": [
            {
              "id": "msg-000000000002-abcd1234",
              "seq": 2,
              "client_msg_id": "11111111-2222-4333-8444-555555555555",
              "scope": "channel",
              "channel_id": "root",
              "sender_identity": "alice",
              "sender_display_name": "Alice",
              "body": "hello world",
              "format": "markdown",
              "created_at": "2026-12-25T00:00:00Z"
            }
          ],
          "next_cursor": "msg-000000000002-abcd1234",
          "has_more": true,
          "read_cursor": {
            "identity": "alice",
            "channel_id": "root",
            "last_read_message_id": "msg-000000000001-00000000",
            "unread_count": 1,
            "updated_at": "2026-12-25T00:00:01Z"
          }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(MessageListResponse.self, from: json)
        #expect(decoded.hasMore)
        #expect(decoded.nextCursor == "msg-000000000002-abcd1234")
        #expect(decoded.messages.count == 1)
        #expect(decoded.messages[0].scope == .channel)
        #expect(decoded.messages[0].format == .markdown)
        #expect(decoded.readCursor?.unreadCount == 1)
    }

    @Test("Parses message_created SSE frame")
    func parsesMessageCreatedSSE() {
        var parser = MumboSSEEventParser()
        #expect(parser.feedLine("id: 7") == nil)
        #expect(parser.feedLine("event: message_created") == nil)
        let payload = #"data: {"id":7,"timestamp":"2026-12-25T00:00:00Z","type":"message_created","channel_id":"root","room_name":"mumbo-root","identity":"alice","message":{"id":"msg-1","seq":1,"client_msg_id":"11111111-2222-4333-8444-555555555555","scope":"channel","channel_id":"root","sender_identity":"alice","body":"hi","format":"plain","created_at":"2026-12-25T00:00:00Z"}}"#
        #expect(parser.feedLine(payload) == nil)
        let ev = parser.feedLine("")
        #expect(ev?.type == "message_created")
        #expect(ev?.id == 7)
        #expect(ev?.message?.body == "hi")
        #expect(ev?.message?.clientMsgID == "11111111-2222-4333-8444-555555555555")
    }

    @Test("Encodes CreateMessageRequest with canonical snake_case keys")
    func encodesCreateMessageRequest() throws {
        let req = CreateMessageRequest(
            clientMsgID: "11111111-2222-4333-8444-555555555555",
            body: "ping",
            format: .markdown
        )
        let data = try JSONEncoder().encode(req)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(obj?["client_msg_id"] as? String == "11111111-2222-4333-8444-555555555555")
        #expect(obj?["body"] as? String == "ping")
        #expect(obj?["format"] as? String == "markdown")
    }
}
