// The generated module is present only in hosted builds.
declare module '#albedo-iroh-web' {
  export interface IrohRequest {
    response(): Promise<string>;
    read(): Promise<Uint8Array<ArrayBuffer> | undefined>;
    cancel(): void;
  }

  export interface IrohSocket {
    ready(): Promise<void>;
    send(data: string | Uint8Array): Promise<void>;
    read(): Promise<string | Uint8Array<ArrayBuffer> | undefined>;
    close(): void;
  }

  export interface IrohClient {
    request(
      method: string,
      path: string,
      headers: string,
      body: Uint8Array,
    ): IrohRequest;
    socket(path: string): IrohSocket;
    close(): void;
    closed(): Promise<void>;
  }

  export function inspect_invitation(invitation: string): string;
  export function invitation_host(invitation: string): string;
  type Sign = (
    message: Uint8Array<ArrayBuffer>,
  ) => Promise<Uint8Array<ArrayBuffer>>;
  export function pair(
    invitation: string,
    host: string,
    signer: string,
    sign: Sign,
    name?: string,
  ): Promise<void>;
  export function connect(
    host: string,
    signer: string,
    sign: Sign,
  ): Promise<IrohClient>;
  export default function init(): Promise<unknown>;
}
