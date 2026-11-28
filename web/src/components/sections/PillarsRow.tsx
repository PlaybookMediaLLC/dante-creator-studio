import { EDITORIAL_PILLARS } from '../../data/site'
import { CpuIcon, ExportIcon, NotchIcon } from '../icons/Icons'
import { BandFrame } from '../layout/BandFrame'

function PillarIcon({ icon }: { icon: 'notch' | 'cpu' | 'export' }) {
  if (icon === 'notch') return <NotchIcon />
  if (icon === 'cpu') return <CpuIcon />
  return <ExportIcon />
}

export function PillarsRow() {
  return (
    <BandFrame>
      <div className="pillars-row">
        {EDITORIAL_PILLARS.map((pillar) => (
          <div key={pillar.label} className="pillar-col">
            <p className="pillar-lead">{pillar.statement}</p>
            <div className="pillar-meta">
              <span className="pillar-ico" aria-hidden="true">
                <PillarIcon icon={pillar.icon} />
              </span>
              <div>
                <b>{pillar.label}</b>
                <small>{pillar.detail}</small>
              </div>
            </div>
          </div>
        ))}
      </div>
    </BandFrame>
  )
}
