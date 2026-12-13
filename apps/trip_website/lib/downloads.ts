import { createClient } from "@supabase/supabase-js"
import { z } from "zod"

/**
 * App download centre. Builds live in the private `app-downloads` bucket of this
 * deployment's Supabase project; `manifest.json` at the bucket root lists them
 * (written by scripts/release/publish-android.sh). Files are served through
 * short-lived signed URLs from /download/[app]/[version].
 */
export const DOWNLOADS_BUCKET = "app-downloads"
export const APPS = ["rider", "driver"] as const
export type AppId = (typeof APPS)[number]

const variantSchema = z.object({
  abi: z.string(),
  fileName: z.string(),
  path: z.string(),
  sizeBytes: z.number().int().nonnegative(),
  sha256: z.string().regex(/^[0-9a-f]{64}$/),
})
export type BuildVariant = z.infer<typeof variantSchema>

const buildSchema = z.object({
  app: z.enum(APPS),
  platform: z.literal("android"),
  environment: z.enum(["staging", "production"]),
  version: z.string(),
  buildNumber: z.number().int(),
  releasedAt: z.string(),
  fileName: z.string(),
  path: z.string(),
  sizeBytes: z.number().int().nonnegative(),
  sha256: z.string().regex(/^[0-9a-f]{64}$/),
  notes: z.string().default(""),
  abi: z.string().optional(),
  variants: z.array(variantSchema).optional(),
  bundlePath: z.string().optional(),
})
export type AppBuild = z.infer<typeof buildSchema>

const manifestSchema = z.object({
  schema: z.literal(1),
  environment: z.enum(["staging", "production"]),
  updatedAt: z.string(),
  builds: z.array(buildSchema),
})
export type DownloadsManifest = z.infer<typeof manifestSchema>

function storageClient() {
  const url = process.env.SUPABASE_URL || process.env.NEXT_PUBLIC_SUPABASE_URL
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY
  if (!url || !key) return null
  return createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } }).storage
}

export async function getDownloadsManifest(): Promise<DownloadsManifest | null> {
  const storage = storageClient()
  if (!storage) return null
  // A fresh signed URL per read: each one is unique, so the storage CDN can never serve a
  // stale manifest (a plain download of the same path may be cached for up to an hour).
  const { data: signed, error } = await storage.from(DOWNLOADS_BUCKET).createSignedUrl("manifest.json", 60)
  if (error || !signed) return null
  const res = await fetch(signed.signedUrl, { cache: "no-store" })
  if (!res.ok) return null
  const parsed = manifestSchema.safeParse(await res.json())
  return parsed.success ? parsed.data : null
}

/** Newest first, per app. */
export function buildsFor(manifest: DownloadsManifest | null, app: AppId): AppBuild[] {
  return (manifest?.builds ?? [])
    .filter((b) => b.app === app)
    .sort((a, b) => b.buildNumber - a.buildNumber || b.releasedAt.localeCompare(a.releasedAt))
}

/** The APK for one ABI (default: the build's primary file, arm64-v8a). */
export function pickVariant(build: AppBuild, abi?: string | null): BuildVariant | null {
  const primary: BuildVariant = {
    abi: build.abi ?? "universal",
    fileName: build.fileName,
    path: build.path,
    sizeBytes: build.sizeBytes,
    sha256: build.sha256,
  }
  if (!abi) return primary
  return build.variants?.find((v) => v.abi === abi) ?? (primary.abi === abi ? primary : null)
}

export async function signedDownloadUrl(file: BuildVariant): Promise<string | null> {
  const storage = storageClient()
  if (!storage) return null
  const { data, error } = await storage
    .from(DOWNLOADS_BUCKET)
    .createSignedUrl(file.path, 600, { download: file.fileName })
  return error || !data ? null : data.signedUrl
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(0)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}
