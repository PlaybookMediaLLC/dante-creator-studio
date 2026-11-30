import { createContext, useContext } from 'react'
import { FALLBACK_RELEASE, type ReleaseInfo } from '../../data/site'

interface DownloadContextValue {
  release: ReleaseInfo
  isOpen: boolean
  openDownload: () => void
  closeDownload: () => void
  /** Trigger element captured synchronously before the background shell becomes inert. */
  returnFocusRef?: React.RefObject<HTMLElement | null>
}

export const DownloadContext = createContext<DownloadContextValue>({
  release: FALLBACK_RELEASE,
  isOpen: false,
  openDownload: () => {},
  closeDownload: () => {},
})

export function useDownloadModal() {
  return useContext(DownloadContext)
}
