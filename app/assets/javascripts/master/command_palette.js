// Cmd+K (Ctrl+K off macOS): search the columns of the current screen and the
// pages of the left menu. ↑/↓ move through the matches, Enter or a click opens
// one, Esc closes the search and removes the highlights.
(function($) {
  var $palette, $input, $counter, $results;
  var matches = [];
  var current = -1;
  var openedSubmenus = [];
  var lastFocus = null;
  var flashTimer = null;

  function textOf(html) {
    return new DOMParser().parseFromString(html || '', 'text/html').body.textContent.trim();
  }

  function highlight(text, query) {
    var lower = text.toLowerCase();
    var html = '';
    var from = 0;
    var at;
    while ((at = lower.indexOf(query, from)) > -1) {
      html += escapeHtml(text.slice(from, at)) + '<mark>' + escapeHtml(text.slice(at, at + query.length)) + '</mark>';
      from = at + query.length;
    }
    return html + escapeHtml(text.slice(from));
  }

  // gridManager.grids keeps the grids of the screens loaded before, so keep
  // only the grids of the current screen.
  function columnEntries() {
    var entries = [];
    $.each(gridManager.grids, function(_, grid) {
      if (!$.contains(document, grid.getContainerNode())) return;
      var gridTitle = grid.container.find('.grid-header h2').first().text().trim();
      $.each(grid.getColumns(), function(index, column) {
        var title = textOf(column.name);
        if (title) entries.push({ type: 'column', title: title, context: gridTitle, icon: 'view_column', grid: grid, column: column });
      });
    });
    return entries;
  }

  function pageEntries() {
    var entries = [];
    $('#menu li.item').not('.pinned-item').each(function() {
      if (this.style.display === 'none') return;
      var $item = $(this);
      var $link = $item.children('a').not('.reverse').first();
      var title = $item.data('title') || $link.text().trim();
      var context = $item.closest('li.submenu').children('a').first().text().trim();
      entries.push({ type: 'page', title: String(title), context: context, icon: $item.data('icon') || 'crop_16_9', item: this, link: $link[0] });
    });
    return entries;
  }

  function search() {
    var query = $input.val().trim().toLowerCase();
    clearHighlights();
    matches = [];
    current = -1;
    $results.empty();

    if (query) {
      matches = columnEntries().concat(pageEntries()).filter(function(entry) {
        return entry.title.toLowerCase().indexOf(query) > -1;
      });
    }

    var lastType = null;
    $.each(matches, function(index, entry) {
      if (entry.type !== lastType) {
        $results.append($('<li class="command-palette-group">').text(entry.type === 'column' ? 'Columns' : 'Pages'));
        lastType = entry.type;
      }
      $('<li class="command-palette-result">')
        .attr('data-index', index)
        .append($('<span class="material-icons">').text(entry.icon))
        .append($('<span class="command-palette-title">').html(highlight(entry.title, query)))
        .append($('<span class="command-palette-context">').text(entry.context))
        .appendTo($results);
    });

    if (query && !matches.length) {
      $results.append($('<li class="command-palette-empty">').text('No results'));
    }

    if (matches.length) {
      select(0);
    } else {
      updateCounter();
    }
  }

  function updateCounter() {
    var query = $input.val().trim();
    $counter.text(query ? (current + 1) + ' of ' + matches.length : '');
  }

  function select(index) {
    if (!matches.length) return;
    clearHighlights();
    current = (index + matches.length) % matches.length;
    updateCounter();

    var $row = $results.find('.command-palette-result').removeClass('selected')
      .filter('[data-index="' + current + '"]').addClass('selected');
    $row[0].scrollIntoView({ block: 'nearest' });

    var entry = matches[current];
    if (entry.type === 'column') {
      var grid = entry.grid;
      var index = grid.getColumnIndex(entry.column.id);
      // Frozen columns are always in view: scrolling to them would move the other columns
      if (index > grid.getOptions().frozenColumn) grid.scrollColumnIntoView(index);
      $(grid.getHeaderColumn(index)).addClass('command-palette-match');
    } else {
      var $submenu = $(entry.item).parent('ul');
      if ($submenu.is(':hidden') && $submenu.closest('#menu').length) {
        $submenu.show();
        openedSubmenus.push($submenu[0]);
      }
      $(entry.item).addClass('command-palette-match');
      entry.item.scrollIntoView({ block: 'nearest' });
    }
  }

  function clearHighlights() {
    clearTimeout(flashTimer);
    $('.command-palette-match').removeClass('command-palette-match');
  }

  function choose() {
    var entry = matches[current];
    if (!entry) return;
    if (entry.type === 'page') {
      openedSubmenus = []; // the menu keeps the submenu of the page open
      close();
      entry.link.click();
    } else {
      var $header = $('.command-palette-match');
      close();
      // The grid stays scrolled to the column; flash its header so the eye finds it
      $header.addClass('command-palette-match');
      flashTimer = setTimeout(function() { $header.removeClass('command-palette-match'); }, 1500);
    }
  }

  function close() {
    if (!$palette || !$palette.is(':visible')) return;
    $palette.hide();
    clearHighlights();
    $(openedSubmenus).hide();
    openedSubmenus = [];
    // Back to the grid cell, so the keyboard keeps working in the grid
    if (lastFocus && $.contains(document, lastFocus)) lastFocus.focus();
  }

  function build() {
    $palette = $(
      '<div id="command-palette" style="display:none">' +
        '<div class="command-palette-bar">' +
          '<span class="material-icons">search</span>' +
          '<input type="text" class="browser-default" placeholder="Search pages and columns" autocomplete="off">' +
          '<span class="command-palette-counter"></span>' +
          '<a href="#" class="command-palette-previous" title="Previous (↑)"><span class="material-icons">keyboard_arrow_up</span></a>' +
          '<a href="#" class="command-palette-next" title="Next (↓)"><span class="material-icons">keyboard_arrow_down</span></a>' +
        '</div>' +
        '<ul class="command-palette-results"></ul>' +
      '</div>'
    ).appendTo('body');
    $input = $palette.find('input');
    $counter = $palette.find('.command-palette-counter');
    $results = $palette.find('.command-palette-results');

    $input.on('input', search);
    $input.on('keydown', function(e) {
      if (e.key === 'ArrowDown') {
        select(current + 1);
      } else if (e.key === 'ArrowUp') {
        select(current - 1);
      } else if (e.key === 'Enter') {
        choose();
      } else if (e.key === 'Escape') {
        close();
      } else {
        return;
      }
      e.preventDefault();
      e.stopPropagation();
    });

    $palette.on('click', '.command-palette-previous', function() { select(current - 1); $input.focus(); return false; });
    $palette.on('click', '.command-palette-next', function() { select(current + 1); $input.focus(); return false; });
    $palette.on('click', '.command-palette-result', function() {
      select(Number($(this).attr('data-index')));
      choose();
    });

    $(document).on('mousedown', function(e) {
      if ($(e.target).closest('#command-palette').length) return;
      // A click on a menu item in a submenu opened by the search must still reach it
      if ($(e.target).closest(openedSubmenus).length) openedSubmenus = [];
      close();
    });
  }

  function open() {
    if (!$palette) build();
    if (!$palette.is(':visible')) lastFocus = document.activeElement;
    $palette.show();
    $input.focus().select();
    search();
  }

  // Capture phase: the grid and its editors handle keydown before it bubbles to document
  var isMac = /Mac/.test(navigator.platform);
  document.addEventListener('keydown', function(e) {
    if ((isMac ? e.metaKey : e.ctrlKey) && !e.shiftKey && !e.altKey && (e.key === 'k' || e.key === 'K')) {
      e.preventDefault();
      e.stopPropagation();
      open();
    }
  }, true);
})(jQuery);
