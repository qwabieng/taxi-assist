import type { Metadata } from "next"
import Link from "next/link"
import { Car, Download, ShieldCheck, Smartphone, UserRound } from "lucide-react"
import { buildsFor, formatBytes, getDownloadsManifest, type AppBuild, type AppId } from "@/lib/downloads"

export const metadata: Metadata = {
  title: "Download Trip",
  description: "Download the Trip Rider and Trip Driver apps for Android.",
}

// Re-read the manifest at most every 5 minutes; downloads themselves are signed per request.
export const revalidate = 300

const APP_INFO: Record<AppId, { name: string; blurb: string; icon: typeof Car }> = {
  rider: {
    name: "Trip Rider",
    blurb: "Book trips, track your driver and pay with cash, card or your Trip wallet.",
    icon: UserRound,
  },
  driver: {
    name: "Trip Driver",
    blurb: "Go online, accept trips and manage your vehicle, documents and earnings.",
    icon: Car,
  },
}

const dateFormat = new Intl.DateTimeFormat("en-ZA", { dateStyle: "medium", timeZone: "Africa/Johannesburg" })

export default async function DownloadPage() {
  const manifest = await getDownloadsManifest()
  const isStaging = manifest?.environment === "staging"

  return (
    <main className="page-enter">
      <section className="mx-auto max-w-7xl px-5 py-16 md:px-8 md:py-24">
        <p className="text-sm font-black uppercase tracking-[0.28em] text-[var(--brand-red)]">Download centre</p>
        <h1 className="mt-5 max-w-3xl text-5xl font-black leading-[0.96] tracking-[-0.06em] md:text-7xl">
          Get the Trip apps
        </h1>
        <p className="mt-6 max-w-2xl text-lg leading-8 muted">
          Android builds of Trip Rider and Trip Driver, straight from us. Each download lists its version, size and
          SHA-256 checksum so you can confirm the file is genuine.
        </p>
        {isStaging ? (
          <p className="mt-6 inline-flex rounded-full border border-amber-400 bg-amber-50 px-4 py-2 text-sm font-bold text-amber-900">
            Staging builds — these connect to the test environment, not live Trip.
          </p>
        ) : null}

        <div className="mt-12 grid gap-6 md:grid-cols-2">
          {(Object.keys(APP_INFO) as AppId[]).map((app) => (
            <AppCard key={app} app={app} builds={buildsFor(manifest, app)} />
          ))}
        </div>
      </section>

      <section className="mx-auto grid max-w-7xl gap-6 px-5 pb-24 md:grid-cols-2 md:px-8">
        <article className="surface rounded-[2rem] border p-6">
          <Smartphone className="size-6 text-[var(--brand-red)]" aria-hidden />
          <h2 className="mt-6 text-2xl font-black tracking-[-0.03em]">Installing on Android</h2>
          <ol className="mt-3 list-decimal space-y-2 pl-5 leading-7 muted">
            <li>Tap Download APK on your phone and open the file when it finishes.</li>
            <li>If Android asks, allow your browser to install unknown apps for this one install.</li>
            <li>Tap Install, then open the app and sign in.</li>
            <li>Updating? Install the new version over the old one — your account stays signed in.</li>
          </ol>
        </article>
        <article className="surface rounded-[2rem] border p-6">
          <ShieldCheck className="size-6 text-[var(--brand-red)]" aria-hidden />
          <h2 className="mt-6 text-2xl font-black tracking-[-0.03em]">Checking the file</h2>
          <p className="mt-3 leading-7 muted">
            Only install Trip apps downloaded from this page. To check a download on a computer, run{" "}
            <code className="rounded bg-black/5 px-1">shasum -a 256 &lt;file&gt;</code> and compare the result with the
            SHA-256 shown above. If they differ, delete the file and{" "}
            <Link href="/contact" className="font-bold underline">
              tell us
            </Link>
            .
          </p>
        </article>
      </section>
    </main>
  )
}

function AppCard({ app, builds }: { app: AppId; builds: AppBuild[] }) {
  const info = APP_INFO[app]
  const Icon = info.icon
  const [latest, ...older] = builds

  return (
    <article id={app} className="surface flex flex-col rounded-[2rem] border p-6">
      <Icon className="size-6 text-[var(--brand-red)]" aria-hidden />
      <h2 className="mt-6 text-3xl font-black tracking-[-0.03em]">{info.name}</h2>
      <p className="mt-3 leading-7 muted">{info.blurb}</p>

      {latest ? (
        <>
          <dl className="mt-6 grid grid-cols-2 gap-x-4 gap-y-2 text-sm">
            <dt className="muted">Version</dt>
            <dd className="font-bold">
              {latest.version} (build {latest.buildNumber})
            </dd>
            <dt className="muted">Released</dt>
            <dd className="font-bold">{dateFormat.format(new Date(latest.releasedAt))}</dd>
            <dt className="muted">Size</dt>
            <dd className="font-bold">{formatBytes(latest.sizeBytes)}</dd>
            <dt className="muted">Requires</dt>
            <dd className="font-bold">Android 6.0 or newer</dd>
          </dl>
          <p className="mt-4 break-all text-xs muted">
            SHA-256: <span className="font-mono">{latest.sha256}</span>
          </p>
          {latest.notes ? <p className="mt-4 whitespace-pre-line text-sm leading-6">{latest.notes}</p> : null}
          <a
            href={`/download/${app}/${encodeURIComponent(latest.version)}`}
            className="focus-ring mt-6 inline-flex items-center justify-center gap-2 rounded-full bg-[var(--brand-red)] px-6 py-3 text-sm font-black text-white transition hover:-translate-y-0.5"
            rel="nofollow"
          >
            <Download className="size-4" aria-hidden /> Download APK
          </a>
          {latest.variants?.some((v) => v.abi === "armeabi-v7a") ? (
            <p className="mt-3 text-sm muted">
              Older 32-bit phone?{" "}
              <a
                className="font-bold underline"
                href={`/download/${app}/${encodeURIComponent(latest.version)}?abi=armeabi-v7a`}
                rel="nofollow"
              >
                Download the 32-bit APK
              </a>
              {" "}(SHA-256 <span className="font-mono text-xs">{latest.variants.find((v) => v.abi === "armeabi-v7a")?.sha256.slice(0, 12)}…</span>)
            </p>
          ) : null}
          {older.length > 0 ? (
            <details className="mt-6 text-sm">
              <summary className="cursor-pointer font-bold">Earlier versions</summary>
              <ul className="mt-3 space-y-2">
                {older.map((b) => (
                  <li key={`${b.version}-${b.buildNumber}`} className="flex justify-between gap-4">
                    <span>
                      {b.version} (build {b.buildNumber}) · {dateFormat.format(new Date(b.releasedAt))}
                    </span>
                    <a className="font-bold underline" href={`/download/${app}/${encodeURIComponent(b.version)}`} rel="nofollow">
                      APK
                    </a>
                  </li>
                ))}
              </ul>
            </details>
          ) : null}
        </>
      ) : (
        <p className="mt-6 rounded-2xl border border-dashed border-[var(--border)] p-4 text-sm muted">
          The Android build is on its way. <Link href={`/contact?topic=${app}`} className="font-bold underline">Leave your details</Link>{" "}
          and we&apos;ll let you know when it&apos;s ready.
        </p>
      )}
    </article>
  )
}
