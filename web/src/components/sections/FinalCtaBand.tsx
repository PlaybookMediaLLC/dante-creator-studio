import { Link } from '@tanstack/react-router'
import { BandFrame } from '../layout/BandFrame'
import { useDownloadModal } from '../layout/DownloadContext'

export function FinalCtaBand() {
  const { openDownload } = useDownloadModal()

  return (
    <BandFrame>
      <div className="end">
        <h2>
          Stay on script.
          <br />
          Never lose eye contact.
        </h2>
        <div className="cta">
          <Link className="btn btn-raised cta-pricing" to="/docs">
            Read Creator Guide
          </Link>
          <Link className="btn btn-raised cta-ios" to="/ios">
            iPhone &amp; iPad (soon)
          </Link>
          <button type="button" className="btn btn-ink" onClick={openDownload}>
            Download for Mac
          </button>
        </div>
      </div>
    </BandFrame>
  )
}
