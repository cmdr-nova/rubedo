// A loopback Photon endpoint using the protobuf definitions shipped with its SDK.
const { createRequire } = require("node:module");
const fs = require("node:fs");
const path = require("node:path");
const [helper, state] = process.argv.slice(2);
const fromHelper = createRequire(helper);
const grpc = fromHelper("@grpc/grpc-js");
const loader = fromHelper("@grpc/proto-loader");
const proto = path.resolve(
  path.dirname(fromHelper.resolve("@photon-ai/advanced-imessage")),
  "../proto",
);
const services = ["chat", "event", "message"].map((name) =>
  path.join(proto, "photon/imessage/v1", name + "_service.proto"),
);
const defs = grpc.loadPackageDefinition(
  loader.loadSync(services, { includeDirs: [proto], longs: Number }),
).photon.imessage.v1;
const server = new grpc.Server();
const recipient = "+15550101111";
const chatGuid = "any;-;" + recipient;
const sender = { address: recipient, service: 1 };

function record(kind, data) {
  fs.appendFileSync(
    path.join(state, "calls"),
    JSON.stringify({ kind, ...data }) + "\n",
  );
}

server.addService(defs.ChatService.service, {
  createChat(call, done) {
    if (
      call.metadata.get("authorization")[0] !== "Bearer local-fixture-token" ||
      call.request.addresses?.[0] !== recipient
    ) {
      return done({
        code: grpc.status.PERMISSION_DENIED,
        message: "invalid pairing",
      });
    }
    done(null, {
      chat: { guid: chatGuid, service: 1, participants: [sender] },
    });
  },
});
server.addService(defs.EventService.service, {
  catchUpEvents(call) {
    const events = JSON.parse(fs.readFileSync(path.join(state, "events")));
    const after = call.request.afterSequence;
    record("poll", { after });
    for (const [index, event] of events.entries()) {
      const sequence = index + 1;
      if (sequence <= (after ?? 0)) continue;
      const message = {
        dateCreated: { seconds: 1 },
        guid: event.guid,
        sender,
        content: { text: event.text },
        isFromMe: !!event.outgoing,
        chatGuids: [chatGuid],
      };
      call.write({
        sequence,
        messageChanged: {
          occurredAt: { seconds: 1 },
          chatGuid,
          isFromMe: !!event.outgoing,
          messageReceived: { message },
        },
      });
    }
    call.write({ complete: { headSequence: events.length } });
    call.end();
  },
});
server.addService(defs.MessageService.service, {
  sendTextMessage(call, done) {
    record("send", call.request);
    done(null, {
      message: {
        dateCreated: { seconds: 2 },
        guid: "sent-guid",
        content: { text: call.request.text },
        isFromMe: true,
      },
    });
  },
});
const key = fs.readFileSync(path.join(__dirname, "localhost.key"));
const cert = fs.readFileSync(path.join(__dirname, "localhost.pem"));
server.bindAsync(
  "127.0.0.1:0",
  grpc.ServerCredentials.createSsl(null, [
    { private_key: key, cert_chain: cert },
  ]),
  (err, port) => {
    if (err) throw err;
    fs.writeFileSync(path.join(state, "address"), "127.0.0.1:" + port);
  },
);
