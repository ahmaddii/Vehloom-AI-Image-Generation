create table if not exists public.reports (
    id uuid default gen_random_uuid() primary key,
    reporter_id uuid references auth.users(id) on delete set null,
    reason text not null,
    details text,
    status text default 'pending',
    created_at timestamp with time zone default timezone('utc'::text, now()) not null
);

-- Enable RLS
alter table public.reports enable row level security;

-- Policies
create policy "Users can insert their own reports"
on public.reports for insert
to authenticated
with check ( auth.uid() = reporter_id );

-- Only admins/moderators should read it in production, but for now we can leave read restricted.
create policy "Users can view their own reports"
on public.reports for select
to authenticated
using ( auth.uid() = reporter_id );
