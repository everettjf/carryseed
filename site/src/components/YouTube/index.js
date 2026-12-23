// SPDX-License-Identifier: GPL-3.0-or-later
import React, { useState } from 'react';
import styles from './styles.module.css';

// A YouTube video that loads only when played: until then, its thumbnail and no YouTube request.
export default function YouTube({ id, title, vertical, className }) {
  const [playing, setPlaying] = useState(false);
  const poster = vertical ? 'oardefault' : 'maxresdefault';
  const classes = [styles.video, vertical && styles.vertical, className].filter(Boolean).join(' ');
  return (
    <figure className={classes}>
      <div className={styles.frame}>
        {playing ? (
          <iframe
            src={`https://www.youtube-nocookie.com/embed/${id}?autoplay=1&rel=0`}
            title={title}
            allow="autoplay; encrypted-media; picture-in-picture; fullscreen"
            allowFullScreen
          />
        ) : (
          <button type="button" className={styles.poster} onClick={() => setPlaying(true)} aria-label={`Play: ${title}`}>
            <img
              src={`https://i.ytimg.com/vi/${id}/${poster}.jpg`}
              onError={(e) => {
                // Not every video has the large thumbnail; this one is always there.
                if (!e.currentTarget.src.endsWith('/hqdefault.jpg')) e.currentTarget.src = `https://i.ytimg.com/vi/${id}/hqdefault.jpg`;
              }}
              alt=""
              loading="lazy"
            />
            <span className={styles.play} aria-hidden="true" />
          </button>
        )}
      </div>
      <figcaption>{title}</figcaption>
    </figure>
  );
}
