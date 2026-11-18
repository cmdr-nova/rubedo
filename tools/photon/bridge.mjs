import { setTimeout as delay } from 'node:timers/promises';

// Only messages we author may be printed in full. SDK errors can include
// addresses, paths, or message content.
export class BridgeError extends Error {}

// Only regular incoming iMessage texts from the paired address enter the inbox.
export function incomingText(event, chatGuid, recipient) {
  if (
    event.type !== 'message.received' ||
    event.chatGuid?.toLowerCase() !== chatGuid.toLowerCase() ||
    event.isFromMe !== false
  ) {
    return null;
  }
  const message = event.message;
  if (
    message.isFromMe !== false ||
    message.itemType !== 'normal' ||
    message.isSystemMessage ||
    message.isServiceMessage ||
    message.reaction ||
    message.sender?.service !== 'iMessage' ||
    message.sender.address?.toLowerCase() !== recipient.toLowerCase() ||
    !message.guid ||
    !message.content?.text?.trim()
  ) {
    return null;
  }
  return {
    guid: message.guid,
    text: message.content.text,
    chatGuid,
    sender: message.sender.address,
  };
}

function validSequence(value) {
  return Number.isSafeInteger(value) && value >= 0;
}

// Each finite replay captures its own head. Only an acknowledged frame can
// become the resume cursor, including the baseline from a new pairing.
export async function replayBatch(
  client,
  { recipient, chatGuid, sequence, publish, idleTimeoutMs = 15000 },
) {
  let previous = sequence;
  const stream = client.events.catchUp(sequence ?? undefined);
  const iterator = stream[Symbol.asyncIterator]();
  try {
    for (;;) {
      const timeout = new AbortController();
      let next;
      try {
        next = await Promise.race([
          iterator.next(),
          delay(idleTimeoutMs, undefined, { signal: timeout.signal }).then(
            () => {
              throw new BridgeError('Photon replay stopped making progress');
            },
          ),
        ]);
      } finally {
        timeout.abort();
      }
      if (next.done) break;
      const event = next.value;
      if (event.type === 'catchup.complete') {
        if (
          !validSequence(event.headSequence) ||
          event.headSequence < (previous ?? 0)
        ) {
          throw new BridgeError('Invalid Photon replay head');
        }
        if (sequence === null || previous !== event.headSequence) {
          await publish(event.headSequence, null);
        }
        return event.headSequence;
      }
      if (
        !validSequence(event.sequence) ||
        (previous !== null && event.sequence <= previous)
      ) {
        throw new BridgeError('Invalid Photon replay order');
      }
      previous = event.sequence;
      if (sequence !== null) {
        await publish(event.sequence, incomingText(event, chatGuid, recipient));
      }
    }
    throw new BridgeError('Photon replay ended before its checkpoint');
  } finally {
    await stream.close?.();
    await iterator.return?.();
  }
}
