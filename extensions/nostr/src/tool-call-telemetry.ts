type PendingToolCallTelemetry = {
  callId: string;
  name: string;
  startedAtMs: number;
  arguments?: Record<string, unknown>;
  summary?: string;
};

type ToolCallTelemetryStart = {
  callId: string;
  name: string;
  arguments?: Record<string, unknown>;
  summary?: string;
};

type ToolCallTelemetryResult = {
  name: string;
  callId?: string;
  durationMs?: number;
  arguments?: Record<string, unknown>;
  summary?: string;
  orphaned?: boolean;
};

export type ToolCallTelemetryTracker = {
  registerStart: (
    name: string,
    startedAtMs: number,
    options?: {
      callId?: string;
      arguments?: Record<string, unknown>;
      summary?: string;
    },
  ) => ToolCallTelemetryStart;
  consumeResult: (
    finishedAtMs: number,
    options?: {
      name?: string;
      arguments?: Record<string, unknown>;
      summary?: string;
    },
  ) => ToolCallTelemetryResult;
  drainPendingResults: (finishedAtMs: number) => ToolCallTelemetryResult[];
  pendingCount: () => number;
};

function toToolArguments(value: unknown): Record<string, unknown> | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return undefined;
  }
  return value as Record<string, unknown>;
}

function normalizeTelemetryInline(value: string, maxLength = 140): string {
  const normalized = value.trim().replace(/\s+/g, " ");
  if (!normalized) {
    return "";
  }
  if (normalized.length <= maxLength) {
    return normalized;
  }
  return `${normalized.slice(0, maxLength - 3)}...`;
}

export function createToolCallTelemetryTracker(runId: string): ToolCallTelemetryTracker {
  let ordinal = 0;
  const pending: PendingToolCallTelemetry[] = [];

  const nextCallId = (): string => {
    const callId = `call_${runId.slice(0, 12)}_${ordinal.toString(36)}`;
    ordinal += 1;
    return callId;
  };

  return {
    registerStart: (name, startedAtMs, options) => {
      const normalizedName = name.trim() || "tool";
      const normalizedCallId = options?.callId?.trim();
      const normalizedArgs = toToolArguments(options?.arguments);
      const normalizedSummary = normalizeTelemetryInline(options?.summary ?? "");
      const call = {
        callId: normalizedCallId || nextCallId(),
        name: normalizedName,
        startedAtMs: Math.max(0, Math.trunc(startedAtMs)),
        ...(normalizedArgs ? { arguments: normalizedArgs } : {}),
        ...(normalizedSummary ? { summary: normalizedSummary } : {}),
      };
      pending.push(call);
      return {
        callId: call.callId,
        name: call.name,
        ...(call.arguments ? { arguments: call.arguments } : {}),
        ...(call.summary ? { summary: call.summary } : {}),
      };
    },
    consumeResult: (finishedAtMs, options) => {
      const call = pending.shift();
      if (!call) {
        const orphanName = options?.name?.trim() || "tool";
        const orphanSummary = normalizeTelemetryInline(options?.summary ?? "");
        const orphanArgs = toToolArguments(options?.arguments);
        return {
          name: orphanName,
          callId: nextCallId(),
          durationMs: 0,
          ...(orphanArgs ? { arguments: orphanArgs } : {}),
          ...(orphanSummary ? { summary: orphanSummary } : {}),
          orphaned: true,
        };
      }
      const durationMs = Math.max(0, Math.trunc(finishedAtMs) - call.startedAtMs);
      const summary = call.summary ?? normalizeTelemetryInline(options?.summary ?? "");
      const args = call.arguments ?? toToolArguments(options?.arguments);
      return {
        name: call.name,
        callId: call.callId,
        durationMs,
        ...(args ? { arguments: args } : {}),
        ...(summary ? { summary } : {}),
      };
    },
    drainPendingResults: (finishedAtMs) => {
      const results: ToolCallTelemetryResult[] = [];
      while (pending.length > 0) {
        const call = pending.shift();
        if (!call) {
          continue;
        }
        const durationMs = Math.max(0, Math.trunc(finishedAtMs) - call.startedAtMs);
        results.push({
          name: call.name,
          callId: call.callId,
          durationMs,
          ...(call.arguments ? { arguments: call.arguments } : {}),
          ...(call.summary ? { summary: call.summary } : {}),
        });
      }
      return results;
    },
    pendingCount: () => pending.length,
  };
}
