import type { ReactNode } from 'react'
import { CircleAlert, LoaderCircle } from 'lucide-react'
import { formatSupabaseError } from '@/lib/supabase/errors'
import { Button } from '@/components/ui/button'

export function Loading({ title = 'Loading workspace…' }: { title?: string }) {
  return <div className="state" role="status"><LoaderCircle className="animate-spin" />{title}</div>
}

export function Failure({ error, retry }: { error: unknown; retry: () => void }) {
  return (
    <div className="state" role="alert">
      <CircleAlert className="text-destructive" />
      <p>{formatSupabaseError(error)}</p>
      <Button variant="outline" onClick={() => retry()}>Try again</Button>
    </div>
  )
}

export function Empty({ title, children }: { title: string; children: ReactNode }) {
  return <div className="state empty"><h2>{title}</h2><p>{children}</p></div>
}

export function Brand() {
  return <img className="brand" src="/nerve.svg" alt="NERve" width="150" height="40" />
}
