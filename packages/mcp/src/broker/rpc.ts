// Transport-neutral node requests: attach, result and events share one implementation between the HTTP
// broker and the native channel bridge. Poll is transport specific (long-poll vs push) and lives elsewhere.
import type { NodeRegistry, NodeSink } from "./nodes.js";
import {
  attachRequestSchema,
  eventsRequestSchema,
  type NodeEvent,
  PROTOCOL_VERSION,
  resultRequestSchema,
  StagehandError,
} from "./protocol.js";

export interface RpcOutcome {
  status: number;
  data: unknown;
}

export function badRequest(message: string): StagehandError {
  return new StagehandError("BAD_REQUEST", message);
}

/** HTTP status and body for an error raised while handling a node request (docs/protocol.md "Errors"). */
export function errorOutcome(err: unknown): RpcOutcome {
  const e = StagehandError.from(err);
  const status =
    e.code === "UNKNOWN_NODE"
      ? 410
      : (e.details as { httpStatus?: number } | undefined)?.httpStatus ?? (e.code === "BAD_REQUEST" ? 400 : 500);
  const obj = e.toObject();
  if ((obj.details as { httpStatus?: number } | undefined)?.httpStatus) delete obj.details;
  return { status, data: { error: obj } };
}

/** Handle POST /attach, /result and /events. `sink` is set for nodes that receive pushed commands. */
export function handleNodeRequest(
  registry: NodeRegistry,
  method: string,
  path: string,
  body: unknown,
  sink?: NodeSink,
  log?: (m: string) => void,
): RpcOutcome {
  try {
    const route = `${method} ${path.replace(/\/+$/, "")}`;
    switch (route) {
      case "POST /attach": {
        const parsed = attachRequestSchema.safeParse(body);
        if (!parsed.success) throw badRequest(`invalid attach body: ${parsed.error.message}`);
        if (parsed.data.protocolVersion !== PROTOCOL_VERSION)
          throw badRequest(`protocolVersion ${parsed.data.protocolVersion} not supported (broker speaks ${PROTOCOL_VERSION})`);
        const out = registry.attach(parsed.data, sink);
        log?.(`attach ${out.nodeId} role=${parsed.data.role} session=${parsed.data.sessionId ?? "-"}`);
        return { status: 200, data: out };
      }
      case "POST /result": {
        const parsed = resultRequestSchema.safeParse(body);
        if (!parsed.success) throw badRequest(`invalid result body: ${parsed.error.message}`);
        registry.result(parsed.data);
        return { status: 200, data: { ok: true } };
      }
      case "POST /events": {
        const parsed = eventsRequestSchema.safeParse(body);
        if (!parsed.success) throw badRequest(`invalid events body: ${parsed.error.message}`);
        return { status: 200, data: { ack: registry.events(parsed.data.node, parsed.data.events as NodeEvent[]) } };
      }
      default:
        return { status: 404, data: { error: { code: "BAD_REQUEST", message: `no route ${route}` } } };
    }
  } catch (err) {
    return errorOutcome(err);
  }
}
