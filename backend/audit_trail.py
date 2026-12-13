"""Query the administrator's activity log and matching export."""

from flask import abort


COLUMNS = (
    ('dt', 'Date/Time'), ('user', 'User'), ('user_role', 'User Role'),
    ('action', 'Action'), ('module', 'Module'), ('ref', 'Reference'),
    ('status', 'Status'), ('details', 'Details'),
)
ROLES = ('Admin', 'Staff', 'Inspector')
STATUSES = ('Approved', 'For Review', 'Reviewed', 'Inspected', 'Inactive')
SORTS = {
    'newest': ('Newest', 'id desc'),
    'oldest': ('Oldest', 'id'),
    'number': ('Reference A–Z', 'ref, id'),
    'number_desc': ('Reference Z–A', 'ref desc, id'),
    'status': ('Status', 'status, id desc'),
}


def select(args, year, year_expression):
    filters = {key: args.get(key, '').strip() for key in ('q', 'role', 'module', 'status', 'sort')}
    if any(len(args.getlist(key)) > 1 for key in filters):
        abort(400, description='Submit one value per audit filter.')
    filters['sort'] = filters['sort'] or 'newest'
    if (len(filters['q']) > 160 or len(filters['module']) > 100
            or filters['role'] not in ('', *ROLES)
            or filters['status'] not in ('', *STATUSES) or filters['sort'] not in SORTS):
        abort(400, description='Choose valid audit filters.')

    clauses = []
    params = []
    if filters['q']:
        clauses.append('strpos(lower(concat_ws(\' \', dt, "user", user_role, action, module, ref, status, details)), lower(?)) > 0')
        params.append(filters['q'])
    for key, column in (('role', 'user_role'), ('module', 'module'), ('status', 'status')):
        if filters[key]:
            clauses.append(f'{column} = ?')
            params.append(filters[key])
    if year:
        clauses.append(year_expression + ' = ?')
        params.append(year)
    fields = ', '.join(f'"{name}"' for name, _ in COLUMNS)
    where = ' where ' + ' and '.join(clauses) if clauses else ''
    sql = f'select {fields} from audit_trail records{where} order by {SORTS[filters["sort"]][1]}'
    filters['year'] = year
    return sql, params, filters
