// Server-to-server ITN check: PayFast must confirm it sent this exact notification.
// https://developers.payfast.co.za/docs#step_4_confirm_payment (step 4: "Server confirmation")

export function payfastValidateUrl(): string {
  const checkoutUrl = process.env.PAYFAST_CHECKOUT_URL || 'https://sandbox.payfast.co.za/eng/process';
  const host = new URL(checkoutUrl).host;
  return `https://${host}/eng/query/validate`;
}

/** Returns true only when PayFast answers VALID for the raw ITN body. */
export async function validatePayfastItn(rawBody: string): Promise<boolean> {
  if (process.env.PAYFAST_SKIP_ITN_VALIDATION === 'true' && process.env.VERCEL_ENV !== 'production') {
    return true;
  }
  try {
    const response = await fetch(payfastValidateUrl(), {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: rawBody,
      cache: 'no-store',
    });
    const text = (await response.text()).trim();
    return response.ok && text === 'VALID';
  } catch {
    return false;
  }
}
