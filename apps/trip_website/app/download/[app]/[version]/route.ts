import { NextResponse } from "next/server"
import { APPS, buildsFor, getDownloadsManifest, pickVariant, signedDownloadUrl, type AppId } from "@/lib/downloads"

export const dynamic = "force-dynamic"

/**
 * GET /download/rider/latest  or  /download/rider/0.1.1[?abi=armeabi-v7a]
 * Redirects to a 10-minute signed URL for the APK in the private app-downloads bucket.
 */
export async function GET(request: Request, context: { params: Promise<{ app: string; version: string }> }) {
  const { app, version } = await context.params
  if (!APPS.includes(app as AppId)) {
    return NextResponse.json({ error: "unknown_app" }, { status: 404 })
  }

  const builds = buildsFor(await getDownloadsManifest(), app as AppId)
  const build = version === "latest" ? builds[0] : builds.find((b) => b.version === version)
  if (!build) {
    return NextResponse.json({ error: "build_not_found" }, { status: 404 })
  }

  const file = pickVariant(build, new URL(request.url).searchParams.get("abi"))
  if (!file) {
    return NextResponse.json({ error: "abi_not_found" }, { status: 404 })
  }

  const url = await signedDownloadUrl(file)
  if (!url) {
    return NextResponse.json({ error: "download_unavailable" }, { status: 503 })
  }

  return NextResponse.redirect(url, { status: 302, headers: { "Cache-Control": "no-store" } })
}
