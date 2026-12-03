import { FAQ_ITEMS } from '../../data/features'
import { SITE } from '../../data/site'
import { BandFrame } from '../layout/BandFrame'

export function FaqSection() {
  return (
    <BandFrame id="faq">
      <div className="pad split faq-split">
        <div>
          <h2>
            Questions,
            <br />
            answered
          </h2>
          <p className="lede">
            Something else? Write to{' '}
            <a href={`mailto:${SITE.supportEmail}`}>{SITE.supportEmail}</a> and
            our team will help.
          </p>
        </div>

        <div className="faq qa">
          {FAQ_ITEMS.map((item, idx) => (
            <details key={item.question} open={idx === 0}>
              <summary>{item.question}</summary>
              <p>{item.answer}</p>
            </details>
          ))}
        </div>
      </div>
    </BandFrame>
  )
}
