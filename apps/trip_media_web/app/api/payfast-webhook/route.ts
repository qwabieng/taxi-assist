import { NextResponse } from "next/server"
import { confirmPayfastPayment } from "@/lib/payfast/confirm-payment"
import { parsePayfastPaymentRef } from "@/lib/payfast/payment-ref"
import { verifyPayfastSignature } from "@/lib/payfast/signature"
import { validatePayfastItn } from "@/lib/payfast/validate-itn"
import { logActionError, logActionWarn } from "@/lib/server-action-logger"
import { createSupabaseAdminClient } from "@/lib/supabase/admin"
import { notifyOwner } from "@/lib/whatsapp"

// PayFast Instant Transaction Notification. This is the only place a campaign payment
// becomes complete: signature, PayFast server validation, then amount-checked RPCs.
export async function POST(request: Request) {
  const body = await request.text()
  const fields = Object.fromEntries(new URLSearchParams(body))
  const passphrase = process.env.PAYFAST_PASSPHRASE

  if (!verifyPayfastSignature(fields, passphrase)) {
    logActionWarn("trip_media.payfast_itn", "invalid_signature", { m_payment_id: fields.m_payment_id })
    return NextResponse.json({ ok: false, error: "invalid_signature" }, { status: 400 })
  }

  if (process.env.PAYFAST_MERCHANT_ID && fields.merchant_id !== process.env.PAYFAST_MERCHANT_ID) {
    logActionWarn("trip_media.payfast_itn", "merchant_mismatch", { m_payment_id: fields.m_payment_id })
    return NextResponse.json({ ok: false, error: "merchant_mismatch" }, { status: 400 })
  }

  if (!(await validatePayfastItn(body))) {
    logActionWarn("trip_media.payfast_itn", "validation_failed", { m_payment_id: fields.m_payment_id })
    return NextResponse.json({ ok: false, error: "itn_not_valid" }, { status: 400 })
  }

  const parsed = parsePayfastPaymentRef(String(fields.m_payment_id || ""))
  if (!parsed) {
    return NextResponse.json({ ok: false, error: "invalid_payment_ref" }, { status: 400 })
  }

  const admin = createSupabaseAdminClient()
  const paymentStatus = String(fields.payment_status || "").toUpperCase()
  // pf_payment_id + status: PayFast may notify more than once per payment as status changes.
  const eventId = `${fields.pf_payment_id || fields.m_payment_id}:${paymentStatus || "UNKNOWN"}`

  const { data: campaign } = await admin
    .from("ad_campaigns")
    .select("partner_id")
    .eq("campaign_id", parsed.campaignId)
    .maybeSingle()

  const { error: eventError } = await admin.from("partner_billing_events").insert({
    provider: "payfast",
    event_id: eventId,
    type: paymentStatus || "UNKNOWN",
    partner_id: campaign?.partner_id ?? null,
    payload_json: fields,
  })

  if (eventError && !eventError.message.includes("duplicate key")) {
    logActionError("trip_media.payfast_itn", "event_save_failed", eventError)
    return NextResponse.json({ ok: false, error: "event_save_failed" }, { status: 500 })
  }

  // Confirmation RPCs are idempotent, so a duplicate notification is safe to re-apply.
  const { data, error } = await confirmPayfastPayment(admin, parsed, fields)

  if (error) {
    logActionError("trip_media.payfast_itn", "confirm_failed", error, { kind: parsed.kind })
    return NextResponse.json({ ok: false, error: "confirm_failed" }, { status: 500 })
  }

  const result = data as { ok?: boolean; error?: string } | null
  if (result && result.ok === false && result.error !== "payment_not_complete") {
    // Amount mismatch or double funding: acknowledge so PayFast stops retrying, keep it visible.
    logActionWarn("trip_media.payfast_itn", "confirm_rejected", { kind: parsed.kind, error: result.error })
  }

  if (paymentStatus === "COMPLETE" && result?.ok !== false) {
    await notifyOwner(`Trip Media: PayFast payment of R${fields.amount_gross} (${parsed.kind})`, `trip:${eventId}`)
  }

  return NextResponse.json({ ok: true, duplicate: Boolean(eventError), result: data })
}
