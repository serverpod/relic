import React from 'react';
import clsx from 'clsx';

/**
 * A grid of feature cards. `icon` names a Lucide icon that has a
 * `landing-icon-*` class in src/css/custom.css, such as `lock`.
 */
export default function DocFeatureCards({ features }) {
  return (
    <div className="landing-cards">
      {features.map(({ title, description, icon }) => (
        <div key={title} className={clsx('landing-card', `landing-icon-${icon}`)}>
          <h3>{title}</h3>
          <p>{description}</p>
        </div>
      ))}
    </div>
  );
}
