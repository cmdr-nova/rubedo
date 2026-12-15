// A loopback Photon endpoint using the protobuf definitions shipped with its SDK.
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const [state] = process.argv.slice(2);
const grpc = require("@grpc/grpc-js");
const loader = require("@grpc/proto-loader");
const proto = path.join(__dirname, "proto");
const services = ["chat", "event", "message", "attachment"].map((name) =>
  path.join(proto, "photon/imessage/v1", name + "_service.proto"),
);
const defs = grpc.loadPackageDefinition(
  loader.loadSync(services, { includeDirs: [proto], longs: Number }),
).photon.imessage.v1;
const server = new grpc.Server();
const recipient = "+15550101111";
const assignedNumber = "+15550101122";
const token = "local-fixture-token";
const chatGuid = "any;-;" + recipient;

function record(kind, data) {
  fs.appendFileSync(
    path.join(state, "calls"),
    JSON.stringify({ kind, ...data }) + "\n",
  );
}

function readEvents() {
  return JSON.parse(fs.readFileSync(path.join(state, "events")));
}

function messageFrame(event, index) {
  const guid = event.chatGuid ?? chatGuid;
  return {
    sequence: index + 1,
    messageChanged: {
      occurredAt: { seconds: 1 },
      chatGuid: guid,
      isFromMe: !!event.outgoing,
      messageReceived: {
        message: {
          dateCreated: { seconds: 1 },
          guid: event.guid,
          sender: { address: event.sender ?? recipient, service: 1 },
          content: { text: event.text, attachments: event.placeholderOnly ? [] : (event.attachments ?? []) },
          isFromMe: !!event.outgoing,
          chatGuids: [guid],
        },
      },
    },
  };
}

function authorized(call) {
  return call.metadata.get("authorization")[0] === `Bearer ${token}`;
}

// The default is a finished transfer, so tests that do not exercise one need
// no state file. A test writes "pending" or "finished" to `transfer` to move it.
function transferState() {
  try {
    return JSON.parse(fs.readFileSync(path.join(state, "transfer"), "utf8"));
  } catch {
    return "finished";
  }
}

function photoInfo(guid) {
  return {
    guid,
    fileName: "photo.png",
    mimeType: "image/png",
    totalBytes: fs.statSync(path.join(state, "photo")).size,
    transferState: transferState() === "finished" ? 5 : 0,
  };
}

server.addService(defs.ChatService.service, {
  markChatRead(call, done) {
    if (!authorized(call) || call.request.chatGuid !== chatGuid) {
      return done({ code: grpc.status.PERMISSION_DENIED });
    }
    record("read", { chatGuid: call.request.chatGuid });
    done(null, {});
  },
  setTyping(call, done) {
    if (!authorized(call) || call.request.chatGuid !== chatGuid) {
      return done({ code: grpc.status.PERMISSION_DENIED });
    }
    // proto3 leaves a false boolean off the wire.
    record("typing", { on: call.request.isTyping === true });
    done(null, {});
  },
  createChat(call, done) {
    if (!authorized(call) || call.request.addresses?.[0] !== recipient) {
      return done({
        code: grpc.status.PERMISSION_DENIED,
        message: "invalid pairing",
      });
    }
    done(null, {
      chat: {
        guid: chatGuid,
        service: 1,
        participants: [{ address: recipient, service: 1 }],
      },
    });
  },
});
server.addService(defs.AttachmentService.service, {
  uploadAttachment(call, done) {
    if (!authorized(call)) {
      return done({ code: grpc.status.UNAUTHENTICATED });
    }
    const data = Buffer.isBuffer(call.request.data)
      ? call.request.data
      : Buffer.from(call.request.data || []);
    record("upload", {
      fileName: call.request.fileName,
      size: data.length,
      dataBase64: data.toString("base64"),
    });
    if (fs.existsSync(path.join(state, "upload-error"))) {
      const { status, code } = JSON.parse(
        fs.readFileSync(path.join(state, "upload-error")),
      );
      const metadata = new grpc.Metadata();
      metadata.set("error-code", code);
      return done({ code: status, metadata });
    }
    done(null, {
      attachment: {
        guid: "spc-att-fixture",
        fileName: call.request.fileName || "attachment",
        mimeType: "application/octet-stream",
        totalBytes: data.length,
        transferState: 5,
      },
    });
  },
  getAttachmentInfo(call, done) {
    const guid = call.request.attachmentGuid;
    if (!authorized(call) || guid !== "fixture-photo") {
      return done({code: grpc.status.PERMISSION_DENIED});
    }
    record("info", {guid});
    done(null, {attachment: photoInfo(guid)});
  },
  downloadAttachment(call) {
    const guid = call.request.attachmentGuid;
    record("download", {guid});
    if (!authorized(call) || !["fixture-photo", "truncated"].includes(guid)) {
      call.emit("error", {code: grpc.status.PERMISSION_DENIED});
      return;
    }
    if (transferState() !== "finished") {
      call.emit("error", {code: grpc.status.FAILED_PRECONDITION});
      return;
    }
    const photo = fs.readFileSync(path.join(state, "photo"));
    const bytes = guid === "truncated" ? photo.subarray(0, 32) : photo;
    call.write({header: {attachment: photoInfo(guid)}});
    for (let offset = 0; offset < bytes.length; offset += 32768) {
      call.write({primaryChunk: bytes.subarray(offset, offset + 32768)});
    }
    call.write({companionChunk: Buffer.from("Live Photo video")});
    call.end();
  },
});
server.addService(defs.EventService.service, {
  catchUpEvents(call) {
    if (!authorized(call)) {
      call.destroy({ code: grpc.status.UNAUTHENTICATED });
      return;
    }
    const events = readEvents();
    const after = call.request.afterSequence;
    record("poll", { after });
    call.write({heartbeat: {}});
    for (const [index, event] of events.entries()) {
      const sequence = index + 1;
      if (sequence <= (after ?? 0)) continue;
      call.write(messageFrame(event, index));
    }
    call.write({ complete: { headSequence: events.length } });
    call.end();
  },
});
server.addService(defs.MessageService.service, {
  getMessage(call, done) {
    const event = readEvents().find((item) => item.guid === call.request.messageGuid);
    if (!authorized(call) || !event) return done({code: grpc.status.NOT_FOUND});
    const frame = messageFrame({...event, placeholderOnly:false}, 0);
    done(null, {message: frame.messageChanged.messageReceived.message});
  },
  setReaction(call, done) {
    if (!authorized(call)) {
      return done({ code: grpc.status.UNAUTHENTICATED });
    }
    record("react", call.request);
    done(null, {
      message: {
        dateCreated: { seconds: 2 },
        guid: "reaction-guid",
        content: {},
        isFromMe: true,
      },
    });
  },
  sendTextMessage(call, done) {
    if (!authorized(call)) {
      return done({ code: grpc.status.UNAUTHENTICATED });
    }
    record("send", call.request);
    if (fs.existsSync(path.join(state, "send-error"))) {
      const {status, code} = JSON.parse(fs.readFileSync(path.join(state, "send-error")));
      const metadata = new grpc.Metadata();
      metadata.set("error-code", code);
      return done({code: status, metadata});
    }
    done(null, {
      message: {
        dateCreated: { seconds: 2 },
        guid: "sent-guid",
        content: { text: call.request.text },
        isFromMe: true,
      },
    });
  },
  sendAttachmentMessage(call, done) {
    if (!authorized(call)) {
      return done({ code: grpc.status.UNAUTHENTICATED });
    }
    record("send_attachment", call.request);
    if (fs.existsSync(path.join(state, "send-error"))) {
      const { status, code } = JSON.parse(
        fs.readFileSync(path.join(state, "send-error")),
      );
      const metadata = new grpc.Metadata();
      metadata.set("error-code", code);
      return done({ code: status, metadata });
    }
    done(null, {
      message: {
        dateCreated: { seconds: 2 },
        guid: "sent-attachment-guid",
        content: {},
        isFromMe: true,
      },
    });
  },
});
// Both endpoints go out on one stdout line once both listen: the test waits
// on that line, which also ends at once if this process dies first.
const bound = {};
function announce() {
  if (bound.address && bound.cloud) {
    process.stdout.write(JSON.stringify(bound) + "\n");
  }
}
const key = fs.readFileSync(path.join(__dirname, "localhost.key"));
const cert = fs.readFileSync(path.join(__dirname, "localhost.pem"));
server.bindAsync(
  "127.0.0.1:0",
  grpc.ServerCredentials.createSsl(null, [
    { private_key: key, cert_chain: cert },
  ]),
  (err, port) => {
    if (err) throw err;
    bound.address = "127.0.0.1:" + port;
    announce();
  },
);

const project = { id: "fixture-project" };
const user = {
  phoneNumber: recipient,
  assignedPhoneNumber: assignedNumber,
  meta: { opt_in: true },
};
let registered = false;
const cloud = http.createServer(async (request, response) => {
  const expected = Buffer.from("fixture-project:fixture-secret").toString(
    "base64",
  );
  if (request.headers.authorization !== `Basic ${expected}`) {
    response.writeHead(401).end();
    return;
  }
  const projectPath = `/projects/${project.id}/`;
  const route = request.method + " " + request.url;
  let data;
  switch (route) {
    case `POST ${projectPath}imessage/tokens`:
      data = { type: "shared", token, expiresIn: 3600 };
      break;
    case `GET ${projectPath}users/`:
      data = registered ? [user] : [];
      break;
    case `POST ${projectPath}users/`: {
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const input = JSON.parse(Buffer.concat(chunks));
      if (input.type !== "shared" || input.phoneNumber !== recipient) {
        response.writeHead(400).end();
        return;
      }
      registered = true;
      data = user;
      break;
    }
    default:
      record("unexpected-http", { route });
      response.writeHead(404).end();
      return;
  }
  record("cloud", { route });
  response
    .writeHead(200, { "Content-Type": "application/json" })
    .end(JSON.stringify({ succeed: true, data }));
});
cloud.listen(0, "127.0.0.1", () => {
  bound.cloud = `http://127.0.0.1:${cloud.address().port}`;
  announce();
});
