import { useState } from 'react';
import { CalendarDays, ChevronLeft, ChevronRight, History } from 'lucide-react';
import { dateKey } from '../visits.js';

const monthFormat = new Intl.DateTimeFormat('ru-RU', { month: 'long', year: 'numeric' });
const dayFormat = new Intl.DateTimeFormat('ru-RU', { day: 'numeric', month: 'long', year: 'numeric' });
const weekDays = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];

function visitDayBackground(colors) {
  const tints = colors.map(color => `color-mix(in srgb, ${color} 34%, transparent)`);
  if (tints.length < 2) return tints[0];
  const stops = tints.map((tint, index) =>
    `${tint} ${index * 100 / tints.length}% ${(index + 1) * 100 / tints.length}%`
  );
  return `linear-gradient(to right, ${stops.join(', ')})`;
}

export default function VisitCalendar({ days, members, getMemberColor, total, historyDate, onOpenHistory }) {
  const [pickedDate, setPickedDate] = useState('');
  const newest = days.reduce((latest, row) => row.visited_on > latest ? row.visited_on : latest, '');
  const selected = pickedDate || historyDate || newest || dateKey(new Date());
  const [month, setMonth] = useState(null);
  const visible = month || selected.slice(0, 7);
  const [year, monthNumber] = visible.split('-').map(Number);
  const firstDay = new Date(year, monthNumber - 1, 1, 12);
  const lastDay = new Date(year, monthNumber, 0).getDate();
  const start = (firstDay.getDay() + 6) % 7;
  const membersById = new Map(members.map(member => [member.user_id, member]));
  const byDate = new Map();
  for (const row of days) {
    const entries = byDate.get(row.visited_on) || [];
    entries.push(row);
    byDate.set(row.visited_on, entries);
  }
  const count = rows => (rows || []).reduce((sum, row) => sum + Number(row.visit_count || 1), 0);
  const missed = Math.max(0, total - count(days));
  const selectedRows = byDate.get(selected) || [];
  const moveMonth = delta => setMonth(dateKey(new Date(year, monthNumber - 1 + delta, 1, 12)).slice(0, 7));

  return <section className="visit-calendar" aria-label="Календарь посещений">
    <h3><CalendarDays size={14} aria-hidden="true"/> Календарь посещений</h3>
    <div className="visit-calendar-month">
      <button type="button" className="icon-button" onClick={() => moveMonth(-1)} aria-label="Предыдущий месяц"><ChevronLeft size={14}/></button>
      <strong aria-live="polite">{monthFormat.format(firstDay)}</strong>
      <button type="button" className="icon-button" onClick={() => moveMonth(1)} aria-label="Следующий месяц"><ChevronRight size={14}/></button>
    </div>
    <div className="visit-calendar-grid">
      {weekDays.map(day => <small key={day}>{day}</small>)}
      {Array.from({ length: start }, (_, i) => <span key={'blank-' + i}/>)}
      {Array.from({ length: lastDay }, (_, i) => {
        const key = visible + '-' + String(i + 1).padStart(2, '0');
        const rows = byDate.get(key) || [];
        const totalForDay = count(rows);
        const colors = [...new Set(rows.map(({ user_id }) =>
          getMemberColor(membersById.get(user_id) || { user_id })
        ))];
        return <button type="button" key={key} className={totalForDay ? 'has-visits' : ''}
          style={totalForDay ? { '--visit-day-background': visitDayBackground(colors) } : undefined}
          aria-pressed={key === selected}
          aria-label={dayFormat.format(new Date(key + 'T12:00:00')) + ', посещений: ' + totalForDay}
          onClick={() => setPickedDate(key)}>
          <span>{i + 1}</span>{totalForDay > 0 && <small className="visit-calendar-count" aria-hidden="true">
            {totalForDay > 9 ? '9+' : totalForDay}
          </small>}
        </button>;
      })}
    </div>
    <div className="visit-calendar-detail" aria-live="polite">
      <b>{dayFormat.format(new Date(selected + 'T12:00:00'))}</b>
      {selectedRows.length ? selectedRows.map(row => <span key={row.user_id}>
        {membersById.get(row.user_id)?.display_name || 'Участник'} · {row.visit_count || 1}
      </span>) : <span>На эту дату визитов нет</span>}
      {missed > 0 && <span className="visit-calendar-undated">Без точной даты · {missed}</span>}
    </div>
    {days.length > 0 && <button className="button secondary compact" type="button"
      onClick={() => onOpenHistory(selected)}><History size={13}/> Показать в истории на карте</button>}
  </section>;
}
