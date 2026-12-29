import { useMutation, useQueryClient } from '@tanstack/react-query'
import { supabase } from '@/lib/supabase/client'
import { formatSupabaseError } from '@/lib/supabase/errors'
import { useAssignmentMembers } from '../projects/queries'
import { useProject } from '../projects/useProject'
import { useQualityAccess } from './api'

export function ManagerSettings() {
  const project = useProject()
  const members = useAssignmentMembers(project.id, true)
  const access = useQualityAccess(project.id)
  const client = useQueryClient()
  const update = useMutation({
    mutationFn: async (id: string) => {
      const { data, error } = await supabase.rpc('quality_access', {
        p_project: project.id, p_reviewer: id, p_enable: !access.data?.includes(id),
      })
      if (error) throw error
      client.setQueryData(['quality-access', project.id], data)
      void client.invalidateQueries({ queryKey: ['quality'] })
    },
  })
  const error = access.error || members.error || update.error
  return <section className="panel padded space-y-3">
    <h2>Manager access</h2>
    <p>Managers can compare submissions, request revisions and approve independent decisions. Owners and admins are included.</p>
    {members.data?.filter(m => m.role === 'reviewer').map(m => <label className="flex gap-2" key={m.user_id}>
      <input type="checkbox" disabled={!access.data || update.isPending} checked={!!access.data?.includes(m.user_id)}
        onChange={() => update.mutate(m.user_id)} />Manager · {project.names.get(m.user_id) ?? m.email ?? m.user_id}
    </label>)}
    {!!error && <p role="alert">{formatSupabaseError(error)}</p>}
  </section>
}
