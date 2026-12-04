// A select cannot use an empty value. Keep its sentinel distinct from the real
// OpenAI reasoning_effort="none", which explicitly disables gateway reasoning.
export const NOT_SENT = "__not_sent__";
export const fromProfileStore = (value?: string) => (value ? value : NOT_SENT);
export const toProfileStore = (value: string) => (value === NOT_SENT ? "" : value);
