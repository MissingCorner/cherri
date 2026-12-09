// Cherri relay — lets Cherri apps on different networks share a meeting.
//
// The host and its viewers all connect *out* to a room here, so nobody needs
// an open port. The relay only forwards: what the host sends goes to every
// viewer in the room, what a viewer sends goes to the host. Everything is
// encrypted end to end with the meeting's join code, which never reaches
// this server — the room name is a one-way hash of it — so the relay can't
// read a word of the meeting. Nothing is stored.
//
//   wss://<relay>/room/<32 hex chars>?role=host|viewer

import { DurableObject } from "cloudflare:workers";

const MAX_VIEWERS = 50;
const MAX_MESSAGE_BYTES = 1 << 20;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const room = url.pathname.match(/^\/room\/([0-9a-f]{32})$/);
    if (!room) {
      return new Response("Cherri relay\n", { status: url.pathname === "/" ? 200 : 404 });
    }
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("Expected a WebSocket\n", { status: 426 });
    }
    const role = url.searchParams.get("role");
    if (role !== "host" && role !== "viewer") {
      return new Response("role must be host or viewer\n", { status: 400 });
    }
    // One Durable Object per room: every connection to a room lands on the
    // same instance, wherever in the world it comes from.
    return env.ROOMS.get(env.ROOMS.idFromName(room[1])).fetch(request);
  },
};

export class Room extends DurableObject {
  async fetch(request) {
    const role = new URL(request.url).searchParams.get("role");
    if (role === "viewer" && this.ctx.getWebSockets("viewer").length >= MAX_VIEWERS) {
      return new Response("Room is full\n", { status: 503 });
    }
    // A host that reconnects replaces its old connection.
    if (role === "host") {
      for (const old of this.ctx.getWebSockets("host")) {
        try { old.close(4000, "Replaced by a newer host connection"); } catch {}
      }
    }
    const [client, server] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(server, [role]);
    return new Response(null, { status: 101, webSocket: client });
  }

  webSocketMessage(socket, message) {
    const size = typeof message === "string" ? message.length : message.byteLength;
    if (size > MAX_MESSAGE_BYTES) {
      socket.close(1009, "Message too large");
      return;
    }
    const to = this.ctx.getTags(socket)[0] === "host" ? "viewer" : "host";
    for (const peer of this.ctx.getWebSockets(to)) {
      try { peer.send(message); } catch {}
    }
  }

  webSocketClose(socket, code, reason) {
    try { socket.close(code, reason); } catch {}
  }

  webSocketError(socket) {
    try { socket.close(1011, "Connection error"); } catch {}
  }
}
