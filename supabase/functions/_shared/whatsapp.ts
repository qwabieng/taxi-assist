// WhatsApp messages through whatsapp.qwabi.co.za. Server code only: the key must never
// reach the browser. Does nothing until WHATSAPP_API_KEY is set, and never throws, so a
// WhatsApp problem cannot break a checkout, form or webhook.
// Source: qwabi-apps/apps/whatsapp-api/client/qwabi-whatsapp.ts

async function queue(to: string, text: string, id?: string): Promise<boolean> {
  const key = Deno.env.get('WHATSAPP_API_KEY');
  if (!key) return false;
  try {
    const response = await fetch(`${Deno.env.get('WHATSAPP_API_URL') || 'https://whatsapp.qwabi.co.za'}/api/v1/messages`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${key}`,
        'Content-Type': 'application/json',
        ...(id ? { 'Idempotency-Key': id } : {}),
      },
      body: JSON.stringify({ to, text: text.slice(0, 4000), queue: true }),
      signal: AbortSignal.timeout(15_000),
    });
    if (!response.ok) console.error('WhatsApp not queued', response.status);
    return response.ok;
  } catch (error) {
    console.error('WhatsApp not queued', error instanceof Error ? error.message : error);
    return false;
  }
}

/** Alert the business owner. Pass an id (order or enquiry id) so a retry sends once. */
export const notifyOwner = (text: string, id?: string) => queue('owner', text, id && `owner:${id}`);

/** Message a customer who gave their number and expects to hear from you. */
export const messageCustomer = (phone: string | null | undefined, text: string, id?: string) =>
  phone && /^\+?[\d\s()-]{9,20}$/.test(phone.trim()) ? queue(phone.trim(), text, id && `customer:${id}`) : Promise.resolve(false);
