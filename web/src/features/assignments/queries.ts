import { useQuery } from '@tanstack/react-query'
import { supabase } from '@/lib/supabase/client'
import { useProject } from '../projects/useProject'

export function useAssignments(refresh: boolean, enabled = true) {
  const project = useProject()
  return useQuery({
    queryKey: ['assignments', project.id, project.role],
    enabled: enabled && project.role !== 'viewer',
    queryFn: async ({ signal }) => {
      const { data, error } = await supabase.rpc('list_assignments', { p_project: project.id }).abortSignal(signal)
      if (error) throw error
      return data
    },
    staleTime: 0,
    refetchInterval: refresh ? 30000 : false,
  })
}
