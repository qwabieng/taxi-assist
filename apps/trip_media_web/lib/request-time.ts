// Server components render once per request, so reading the clock here is intentional.
// Kept in one helper so render code stays free of direct impure calls.
export const requestTimeMs = (): number => Date.now();
